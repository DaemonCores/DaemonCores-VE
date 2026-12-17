package PVE::Storage::Custom::ZfsDirPlugin;

# ---------------------------------------------------------------------------
# Not enabled by default: the storage type exists once a 'zfsdir:' stanza is
# registered in /etc/pve/storage.cfg. Design and limits: the 2026-12-16
# "zfsdir" entry of the wiki Handoff-Changes page.
#
# A container storage type whose volumes are ZFS DATASETS laid out at the very
# paths the built-in dir plugin uses (<path>/images/<vmid>/subvol-<vmid>-disk-N
# .subvol). The path stays a directory, so the composefs/bind model of
# pvect-ostree keeps working unchanged; what changes is what holds it:
#
#   - the volume has no fixed size (nothing is preallocated), so space is
#     returned as soon as files are deleted — the shrink problem of a zvol
#     (a block device whose volsize cannot be reduced) does not exist here;
#   - a per-volume quota is enforced by the filesystem itself (refquota), the
#     ZFS equivalent of a project quota;
#   - the volume can be snapshotted, rolled back and its snapshots deleted,
#     per volume, through the standard PVE storage hooks — which a directory
#     inside a dataset can never offer (ZFS snapshots a dataset, not a
#     subdirectory).
#
# Deliberately NOT reimplemented: nothing of the dir plugin is copied. The
# storage config carries 'path' (where the datasets mount) and 'zfsroot' (the
# dataset prefix); every volume lives at <zfsroot>/images/<vmid>/<name> and
# mounts itself at <path>/images/<vmid>/<name>.
# ---------------------------------------------------------------------------

use strict;
use warnings;

use File::Path qw(make_path);
use PVE::Tools qw(run_command);
use PVE::Storage::Plugin;

use base qw(PVE::Storage::Plugin);

sub api {
    # Keep in range of the storage API this was written against.
    return 15;
}

sub type {
    return 'zfsdir';
}

# SectionConfig keeps ONE property list for every storage type and refuses a
# second definition of the same name, so this type adds only zfsroot: 'path',
# 'content', 'bwlimit' and the rest come from the base plugin.
sub properties {
    return {
        zfsroot => {
            description => "ZFS dataset that holds the volumes, e.g. DATA/vm-disks.",
            type        => 'string',
            optional    => 1,
        },
    };
}

# SectionConfig only accepts the keys listed here ('unexpected property'
# otherwise), so the dir-storage keys this type uses are declared explicitly.
sub options {
    return {
        path                    => { fixed => 1 },
        'content-dirs'          => { optional => 1 },
        nodes                   => { optional => 1 },
        shared                  => { optional => 1 },
        disable                 => { optional => 1 },
        'prune-backups'         => { optional => 1 },
        'max-protected-backups' => { optional => 1 },
        content                 => { optional => 1 },
        format                  => { optional => 1 },
        is_mountpoint           => { optional => 1 },
        bwlimit                 => { optional => 1 },
        zfsroot                 => { optional => 1 },
        preallocation           => { optional => 1 },
    };
}

sub plugindata {
    return {
        # Same content offer as the dir storage: the volume types (images,
        # rootdir) are the dataset-backed ones; iso/vztmpl/backup/snippets stay
        # plain files in the dir layout (dump/, template/cache/, ...), so the
        # storage can keep hosting backups and templates without a second
        # storage definition.
        content => [
            {
                images => 1, rootdir => 1, vztmpl => 1, iso => 1,
                backup => 1, snippets => 1, none => 1, import => 1,
            },
            { images => 1, rootdir => 1 },
        ],
        # VM disks are image files in one dataset per VM, handled by the dir
        # code; containers ask for 'subvol' explicitly.
        format  => [{ raw => 1, qcow2 => 1, vmdk => 1, subvol => 1 }, 'qcow2'],
    };
}

sub _zfs {
    return $ENV{ZFSDIR_ZFS} if $ENV{ZFSDIR_ZFS};
    for my $c ('/sbin/zfs', '/usr/sbin/zfs', '/usr/bin/zfs') {
        return $c if -x $c;
    }
    return 'zfs';
}

# Run one zfs call and return its trimmed stdout; the error text is kept on
# failure so a refusal upstream (dataset busy, quota below used data) reaches
# the PVE task log instead of vanishing.
sub _run {
    my ($args) = @_;
    my $out = '';
    my $err = '';
    # stderr is collected instead of printed: callers probe datasets that may
    # legitimately be absent ("dataset does not exist" is a normal answer when
    # a volume has not been migrated yet) and must not flood the task log.
    eval {
        run_command([_zfs(), @$args],
            outfunc => sub { $out .= "$_[0]\n" },    # one call per line
            errfunc => sub { $err .= "$_[0]\n" },
            errmsg  => "zfs @$args failed");
    };
    # run_command's message does not carry the collected stderr.
    die "$@$err" if $@;
    $out =~ s/\s+$//;
    return $out;
}

sub _root {
    my ($scfg) = @_;
    my $root = $scfg->{zfsroot} // '';
    return $root if $root ne '';
    # A stanza created from the web UI carries only 'path': the dataset is the
    # one mounted there.
    my $path = $scfg->{path} // die "storage definition has no path\n";
    $root = _run(['list', '-H', '-o', 'name', $path]);
    die "no ZFS dataset holds '$path'\n" if $root eq '';
    return $root;
}

sub _dataset {
    my ($scfg, $volname) = @_;
    # pvedaemon runs in taint mode and names read from a directory or an API
    # call are tainted: only regex captures may reach an exec().
    my (undef, $name, $vmid) = PVE::Storage::Custom::ZfsDirPlugin->parse_volname($volname);
    my ($root) = _root($scfg) =~ m!^([A-Za-z0-9_.:/ -]+)$!
        or die "invalid zfsroot\n";
    return $vmid ? "$root/images/$vmid/$name" : "$root/share/$name";
}

# A volume held by its own dataset; anything else is a plain file.
sub _is_subvol {
    my ($volname) = @_;
    return $volname =~ m!\.subvol$!;
}

# A shared volume is attached to several containers, so no single container's
# snapshot or rollback may touch it: like a bind mount, it stays out of them.
sub _is_share {
    my ($volname) = @_;
    return $volname =~ m!^share/!;
}

# Host id of a container's root, so that unprivileged containers can write.
sub _root_id {
    my ($file) = @_;
    open(my $fh, '<', $file) or return undef;
    while (my $line = <$fh>) {
        return $1 if $line =~ /^root:(\d+):\d+$/;
    }
    return undef;
}

# The dataset holding all image files of one guest.
sub _guest_dataset {
    my ($scfg, $vmid) = @_;
    ($vmid) = $vmid =~ /^(\d+)$/ or die "invalid vmid\n";
    my ($root) = _root($scfg) =~ m!^([A-Za-z0-9_.:/ -]+)$!
        or die "invalid zfsroot\n";
    return ("$root/images/$vmid", "$scfg->{path}/images/$vmid");
}

sub _ensure_guest_dataset {
    my ($scfg, $vmid) = @_;
    my ($ds, $mountpoint) = _guest_dataset($scfg, $vmid);
    return if eval { _run(['list', '-H', '-o', 'name', $ds]); 1 };
    die $@ if $@ !~ /does not exist/;
    my ($dir) = $mountpoint =~ m!^(/.*)$! or die "storage path must be absolute\n";
    _run(['create', '-p', '-o', "mountpoint=$dir", $ds]);
    return;
}

# Public: PVE::LXC mounts a snapshot by dataset name (vzdump snapshot mode).
sub dataset {
    my ($class, $scfg, $volname) = @_;
    return _dataset($scfg, $volname);
}

sub parse_volname {
    my ($class, $volname) = @_;

    if ($volname =~ m!^share/(share-[A-Za-z0-9_.-]+\.subvol)$!) {
        # A volume no guest owns: destroying a container leaves it alone.
        return ('rootdir', $1, 0, undef, undef, 0, 'subvol');    # owner 0: nobody
    }
    if ($volname =~ m!^(\d+)/(subvol-\d+-disk-\d+\.subvol)$!) {
        return ('rootdir', $2, $1, undef, undef, 0, 'subvol');
    } elsif ($volname =~ m!^(\d+)/(vm-\d+-disk-\d+\.subvol)$!) {
        return ('images', $2, $1, undef, undef, 0, 'subvol');
    }
    # Everything else (vztmpl/, backup/, iso/, snippets/, import/) follows the
    # dir storage grammar and lives as a plain file in its subdir.
    return $class->SUPER::parse_volname($volname);
}

sub filesystem_path {
    my ($class, $scfg, $volname, $snapname) = @_;
    my ($vtype, $name, $vmid) = $class->parse_volname($volname);
    # Only subvolumes are dataset-backed; the rest is plain files at the dir
    # layout (super handles them, including the backup/iso subdirs).
    if (!_is_subvol($volname)) {
        return $class->SUPER::filesystem_path($scfg, $volname, $snapname);
    }
    my $path = $scfg->{path} . ($vmid ? "/images/$vmid/" : '/share/') . $name;
    # OpenZFS on Linux does not resolve the Solaris "<dataset>@<snap>" form: a
    # snapshot is reachable only through the hidden .zfs directory (snapdir=
    # hidden keeps it out of ls but it stays traversable). vzdump's snapshot
    # mode reads a container's volumes through this path.
    $path .= '/.zfs/snapshot/' . $snapname if defined($snapname);
    # PVE core reads owner and type from the list form.
    # Owner 0 (nobody) for a shared volume: PVE compares it to the guest's vmid.
    return wantarray ? ($path, $vmid, $vtype) : $path;
}

sub path {
    my ($class, $scfg, $volname, $storeid, $snapname) = @_;
    return $class->filesystem_path($scfg, $volname, $snapname);
}

# ---------------------------------------------------------------- volumes ---

# PVE sizes copies and moves from the returned size, so it is the quota; a
# volume without one reports what it holds ('used' includes its snapshots).
sub volume_size_info {
    my ($class, $scfg, $storeid, $volname, $timeout) = @_;
    return $class->SUPER::volume_size_info($scfg, $storeid, $volname, $timeout)
        if !_is_subvol($volname);
    my $ds = _dataset($scfg, $volname);
    my $props = eval { _run(['get', '-Hp', '-o', 'value', 'refquota,used', $ds]) };
    # Only a volume that is not a dataset (yet) is measured on disk; any other
    # failure must surface instead of silently walking the whole tree.
    die $@ if $@ && $@ !~ /does not exist/;
    if (defined($props)) {
        my ($quota, $used) = split(/\s+/, $props);
        my $size = $quota ? 0 + $quota : 0 + $used;
        return wantarray ? ($size, 'subvol', 0 + $used, undef) : $size;
    }
    # Not a dataset (yet): a volume still living as a plain directory (the
    # state before its migration) is measured on disk instead of reported as
    # 0 B. The path is the same either way.
    my $path = $class->filesystem_path($scfg, $volname);
    return 0 if !-d $path;
    my $out = '';
    run_command(['/usr/bin/du', '-sb', '--apparent-size', '--', $path],
        outfunc => sub { $out .= $_[0] });
    my ($bytes) = $out =~ m/^(\d+)/;
    return $bytes ? 0 + $bytes : 0;
}

sub volume_resize {
    my ($class, $scfg, $storeid, $volname, $size, $running, $snapname) = @_;
    die "cannot resize a snapshot\n" if defined($snapname);
    return $class->SUPER::volume_resize($scfg, $storeid, $volname, $size, $running)
        if !_is_subvol($volname);
    my $ds = _dataset($scfg, $volname);
    my $quota = $size ? int($size / 1024) . 'K' : 'none';
    if ($quota ne 'none') {
        my $used = 0 + _run(['get', '-Hp', '-o', 'value', 'used', $ds]);
        ($quota) = $quota =~ /^(\d+K)$/ or die "invalid size\n";
        die "refusing a quota below the $used bytes already used\n" if $used > $size;
    }
    _run(['set', "refquota=$quota", $ds]);
    return 1;
}

sub alloc_image {
    my ($class, $storeid, $scfg, $vmid, $fmt, $name, $size) = @_;
    # A given name decides: 'pvesm alloc' without --format passes the default.
    my $subvol = $name ? _is_subvol($name) : ($fmt // '') eq 'subvol';
    die "unsupported format '$fmt' for a subvolume\n"
        if $subvol && ($fmt // '') =~ /^(raw|vmdk)$/;
    if (!$subvol) {
        _ensure_guest_dataset($scfg, $vmid);
        return $class->SUPER::alloc_image($storeid, $scfg, $vmid, $fmt, $name, $size);
    }
    if (!$name) {
        my $n = 1;
        $n++ while -d $scfg->{path} . "/images/$vmid/subvol-$vmid-disk-$n.subvol";
        $name = "subvol-$vmid-disk-$n.subvol";
    }
    my $share = $name =~ /^share-/;
    my $volname = $share ? "share/$name" : "$vmid/$name";
    my $ds = _dataset($scfg, $volname);
    my $mountpoint = $class->filesystem_path($scfg, $volname);
    if ($size) { ($size) = $size =~ /^(\d+)$/ or die "invalid size\n"; }
    # -p: the intermediate <zfsroot>/images[/<vmid>] datasets do not exist on a
    # fresh storage and zfs refuses to create a child without its parent.
    my @args = ('create', '-p', '-o', "mountpoint=$mountpoint",
        '-o', 'acltype=posixacl', '-o', 'xattr=sa');
    # alloc_image receives KiB (volume_resize receives bytes).
    push @args, ('-o', "refquota=${size}K") if $size;
    _run([@args, $ds]);
    if ($share) {
        # PVE only hands a new volume to the container that allocates it.
        my $uid = _root_id('/etc/subuid');
        my $gid = _root_id('/etc/subgid');
        if (defined($uid) && defined($gid)) {
            my ($dir) = $mountpoint =~ m!^(/.*)$!;
            chown($uid, $gid, $dir) or die "cannot chown $dir: $!\n";
        }
    }
    return $volname;
}

sub free_image {
    my ($class, $storeid, $scfg, $volname, $isBase, $format) = @_;
    if (!_is_subvol($volname)) {
        $class->SUPER::free_image($storeid, $scfg, $volname, $isBase, $format);
        my (undef, undef, $vmid) = $class->parse_volname($volname);
        my ($ds, $dir) = _guest_dataset($scfg, $vmid);
        if (-d $dir && !_readdir($dir)) {
            _run(['destroy', $ds]);
            rmdir($dir); # zfs may leave the empty mountpoint behind
        }
        return undef;
    }
    my $ds = _dataset($scfg, $volname);
    _run(['destroy', '-r', '-f', $ds]);
    my ($mnt) = $class->filesystem_path($scfg, $volname);
    rmdir($mnt); # the mountpoint zfs may leave behind; only an empty one goes
    # Like the dir storage, leave nothing behind for a vmid without volumes.
    my (undef, undef, $vmid) = $class->parse_volname($volname);
    my $dir = "$scfg->{path}/" . ($vmid ? "images/$vmid" : 'share');
    if (-d $dir && !_readdir($dir)) {
        _run(['destroy', $ds =~ s!/[^/]+$!!r]);
        rmdir($dir);
    }
    return undef;
}

# Is $path a mount point in this process' mount namespace?
sub _is_mounted {
    my ($path) = @_;
    open(my $fh, '<', '/proc/self/mountinfo') or die "cannot read mountinfo: $!\n";
    while (my $line = <$fh>) {
        my @f = split(/ /, $line);
        next if @f < 5;
        my $mp = $f[4];
        $mp =~ s/\\([0-7]{3})/chr(oct($1))/ge;    # mountinfo escaping
        if ($mp eq $path) {
            close($fh);
            return 1;
        }
    }
    close($fh);
    return 0;
}

sub _readdir {
    my ($dir) = @_;
    opendir(my $dh, $dir) or return ();
    my @e = grep { $_ ne '.' && $_ ne '..' } readdir($dh);
    closedir($dh);
    return @e;
}

# Shared volumes belong to no guest. The base listing would file anything
# without a container owner under 'images', so they are added here.
# Guests whose config mounts the volume $volid, lowest id first. Read from the
# cluster-wide container configs, so a share used on another node is found too.
# Only metadata for the listing: the volume stays ownerless (see parse_volname),
# which is what keeps it out of any guest's destroy.
sub _share_users {
    my ($volid) = @_;
    my $root = $ENV{ZFSDIR_CLUSTER_DIR} // '/etc/pve';
    my %users;
    for my $node (_readdir("$root/nodes")) {
        for my $cf (grep { /^\d+\.conf$/ } _readdir("$root/nodes/$node/lxc")) {
            open(my $fh, '<', "$root/nodes/$node/lxc/$cf") or next;
            while (my $line = <$fh>) {
                last if $line =~ /^\[/;    # snapshot sections are not the current config
                $users{ $cf =~ s/\.conf$//r } = 1
                    if $line =~ /^mp\d+:\s*\Q$volid\E(?:,|\s*$)/;
            }
            close($fh);
        }
    }
    return sort { $a <=> $b } keys %users;
}

sub list_volumes {
    my ($class, $storeid, $scfg, $vmid, $content_types) = @_;
    my $res = $class->SUPER::list_volumes($storeid, $scfg, $vmid, $content_types);
    return $res if defined($vmid) || !grep { $_ eq 'rootdir' } @$content_types;
    for my $entry (sort { $a cmp $b } _readdir("$scfg->{path}/share")) {
        my ($fn) = $entry =~ /^(share-[A-Za-z0-9_.-]+\.subvol)$/ or next;
        my $volid = "$storeid:share/$fn";
        my $item = {
            volid   => $volid,
            format  => 'subvol',
            content => 'rootdir',
            size    => scalar($class->volume_size_info($scfg, $storeid, "share/$fn")),
        };
        # Shown as the owner in the volume list. Only the unfiltered listing
        # carries it: a listing filtered by guest is what PVE frees volumes
        # from, and a share must never be among them.
        my ($user) = _share_users($volid);
        $item->{vmid} = int($user) if defined($user);
        push @$res, $item;
    }
    return $res;
}

sub list_images {
    my ($class, $storeid, $scfg, $vmid, $vollist, $cache) = @_;
    my $dir = $scfg->{path} . '/images';
    # The image files are listed by the dir code; it cannot size a subvolume.
    my $files = $class->SUPER::list_images($storeid, $scfg, $vmid, $vollist, $cache);
    my $res = [grep { !_is_subvol($_->{volid}) } @$files];
    for my $id (sort grep { /^\d+$/ } _readdir($dir)) {
        next if defined($vmid) && $vmid != $id;
        for my $fn (sort grep { /^(subvol|vm)-\d+-disk-\d+\.subvol$/ } _readdir("$dir/$id")) {
            my $volname = "$id/$fn";
            my $volid = "$storeid:$volname";
            next if $vollist && !grep { $_ eq $volid } @$vollist;
            push @$res, {
                volid  => $volid,
                format => 'subvol',
                size   => scalar($class->volume_size_info($scfg, $storeid, $volname)),
                vmid   => int($id),
            };
        }
    }
    return $res;
}

# The volumes are plain directories of the host filesystem (each one the
# mountpoint of its dataset), exactly like a dir storage.
#
# Mount state is read from /proc/self/mountinfo, NOT from the ZFS 'mounted'
# property: that property is tracked per mount namespace, and this hook also
# runs from the lxc-start pre-start hook, which lives in the container's own
# namespace - the inherited mount shows in its mountinfo while ZFS still
# answers 'no' there. Mounting here is impossible anyway (the pre-start hook
# runs under the lxc-start AppArmor profile, which denies mounting a ZFS
# filesystem: "DENIED ... comm=zfs fstype=zfs flags=rw,noatime"), so a volume
# that really is unmounted is reported, never mounted behind PVE's back.
sub activate_volume {
    my ($class, $storeid, $scfg, $volname, $snapname, $cache) = @_;
    return $class->SUPER::activate_volume($storeid, $scfg, $volname, $snapname, $cache)
        if !_is_subvol($volname);
    return 1 if defined($snapname);
    my $path = $class->filesystem_path($scfg, $volname);
    die "zfsdir: $path is not mounted - run 'zfs mount -a'\n"
        if !_is_mounted($path);
    return 1;
}

sub deactivate_volume {
    my ($class, $storeid, $scfg, $volname, $snapname, $cache) = @_;
    return 1;
}

# --------------------------------------------------------------- snapshots ---

sub volume_snapshot {
    my ($class, $scfg, $storeid, $volname, $snap) = @_;
    return $class->SUPER::volume_snapshot($scfg, $storeid, $volname, $snap)
        if !_is_subvol($volname);
    return 1 if _is_share($volname);
    ($snap) = $snap =~ /^([A-Za-z0-9_-]+)$/ or die "invalid snapshot name\n";
    my $ds = _dataset($scfg, $volname);
    _run(['snapshot', $ds . '@' . $snap]);
    return 1;
}

sub volume_snapshot_delete {
    my ($class, $scfg, $storeid, $volname, $snap, $running) = @_;
    return $class->SUPER::volume_snapshot_delete($scfg, $storeid, $volname, $snap, $running)
        if !_is_subvol($volname);
    return 1 if _is_share($volname);
    ($snap) = $snap =~ /^([A-Za-z0-9_-]+)$/ or die "invalid snapshot name\n";
    my $ds = _dataset($scfg, $volname);
    _run(['destroy', $ds . '@' . $snap]);
    return 1;
}

sub volume_snapshot_rollback {
    my ($class, $scfg, $storeid, $volname, $snap) = @_;
    return $class->SUPER::volume_snapshot_rollback($scfg, $storeid, $volname, $snap)
        if !_is_subvol($volname);
    return 1 if _is_share($volname);
    ($snap) = $snap =~ /^([A-Za-z0-9_-]+)$/ or die "invalid snapshot name\n";
    my $ds = _dataset($scfg, $volname);
    _run(['rollback', '-r', $ds . '@' . $snap]);
    return 1;
}

sub volume_snapshot_info {
    my ($class, $scfg, $storeid, $volname) = @_;
    return $class->SUPER::volume_snapshot_info($scfg, $storeid, $volname)
        if !_is_subvol($volname);
    my $ds = _dataset($scfg, $volname);
    my $out = _run(['list', '-Hp', '-t', 'snapshot', '-o', 'name,used,creation', '-r', $ds]);
    my $res = {};
    for my $line (split(/\n/, $out)) {
        my ($full, $used, $creation) = split(/\s+/, $line);
        next if !defined($creation);
        my ($snap) = $full =~ /\@([^\@]+)$/;
        next if !defined($snap);
        $res->{$snap} = { used => 0 + $used, creation => 0 + $creation };
    }
    return $res;
}

sub volume_rollback_is_possible {
    my ($class, $scfg, $storeid, $volname, $snap, $cache) = @_;
    return $class->SUPER::volume_rollback_is_possible($scfg, $storeid, $volname, $snap, $cache)
        if !_is_subvol($volname);
    return 1 if _is_share($volname);
    my $info = $class->volume_snapshot_info($scfg, $storeid, $volname);
    return defined($info->{$snap}) ? 1 : 0;
}

sub volume_has_feature {
    my ($class, $scfg, $feature, $storeid, $volname, $snapname, $running, $opts) = @_;
    return $class->SUPER::volume_has_feature(
        $scfg, $feature, $storeid, $volname, $snapname, $running, $opts)
        if !_is_subvol($volname);
    my $features = {
        snapshot   => { current => 1, snap => 1 },
        rollback   => { current => 1, snap => 1 },
        copy       => { current => 1 },
        template   => { current => 1 },
        sparseinit => { current => 1 },
    };
    if (my $f = $features->{$feature}) {
        return 1 if $snapname ? $f->{snap} : $f->{current};
    }
    return 0;
}

# ------------------------------------------------------------------ status ---

# Same shape as the dir plugin's: total/used/avail of the filesystem that
# holds the volumes, read with df so no PVE helper is required.
sub status {
    my ($class, $storeid, $scfg, $cache) = @_;
    my $path = $scfg->{path};
    die "storage definition has no path\n" if !$path;
    my ($used, $avail);
    my $ok = eval {
        my $root = _root($scfg);
        for my $pair (['used', \$used], ['avail', \$avail]) {
            my $v = '';
            run_command([_zfs(), 'get', '-Hp', '-o', 'value', $pair->[0], $root],
                outfunc => sub { $v .= $_[0] });
            $v =~ s/\s+//g;
            die "not a byte count: $v\n" if $v !~ /^\d+$/;
            ${ $pair->[1] } = $v;
        }
        1;
    };
    if (!$ok) {
        my $res = PVE::Tools::df($path, 2) // die "cannot stat the filesystem of $path\n";
        ($used, $avail) = ($res->{used}, $res->{avail});
    }
    return ($used + $avail, $avail, $used, 1);
}

# The plain-file part of the dir layout (backup archives, templates, isos,
# snippets) lives in subdirectories, not datasets. A dir storage gets them
# from its package; a freshly registered zfsdir creates them itself, or the
# first vzdump dies writing into a missing dump/.
sub _ensure_dirs {
    my ($path) = @_;
    return if !defined($path) || !-d $path;
    for my $d (qw(images dump private snippets template/iso template/cache)) {
        my $p = "$path/$d";
        next if -d $p;
        eval { make_path($p) } or warn "zfsdir: cannot create $p: $@\n";
    }
}

sub activate_storage {
    my ($class, $storeid, $scfg, $cache) = @_;
    my $path = $scfg->{path};
    die "storage '$storeid' is not mounted at '$path'\n"
        if !defined($path) || !-d $path;
    # A missing dataset here would silently write volumes on the root filesystem.
    my $fstype = '';
    run_command([_zfs(), 'get', '-Hp', '-o', 'value', 'type', _root($scfg)],
        outfunc => sub { $fstype .= $_[0] });
    $fstype =~ s/\s+//g;
    die "storage '$storeid': no ZFS filesystem dataset at its zfsroot\n" if $fstype ne 'filesystem';
    _ensure_dirs($path);
    # No mount here: this hook also runs from the lxc-start pre-start hook,
    # whose AppArmor profile forbids mounting a ZFS filesystem (denied with
    # flags "rw, noatime" for every volume). Datasets are mounted when they
    # are created and at boot by zfs-mount.service (zfs mount -a); a volume
    # found unmounted at start is reported by activate_volume.
    return 1;
}

1;
