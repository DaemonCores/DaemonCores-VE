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
        format  => [{ subvol => 1 }, 'subvol'],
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
    run_command([_zfs(), @$args],
        outfunc => sub { $out .= "$_[0]\n" },    # one call per line
        errfunc => sub { $err .= $_[0] },
        errmsg  => "zfs @$args failed");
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
    return "$root/images/$vmid/$name";
}

# Public: PVE::LXC mounts a snapshot by dataset name (vzdump snapshot mode).
sub dataset {
    my ($class, $scfg, $volname) = @_;
    return _dataset($scfg, $volname);
}

sub parse_volname {
    my ($class, $volname) = @_;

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
    # Only the two volume types are dataset-backed; the rest is plain files at
    # the dir layout (super handles them, including the backup/iso subdirs).
    if ($vtype ne 'rootdir' && $vtype ne 'images') {
        return $class->SUPER::filesystem_path($scfg, $volname, $snapname);
    }
    my $path = $scfg->{path} . '/images/' . $vmid . '/' . $name;
    $path .= '@' . $snapname if defined($snapname);
    # PVE core reads owner and type from the list form.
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
    my ($vtype) = $class->parse_volname($volname);
    return $class->SUPER::volume_size_info($scfg, $storeid, $volname, $timeout)
        if $vtype ne 'rootdir' && $vtype ne 'images';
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
    die "unsupported format '$fmt'\n" if defined($fmt) && $fmt ne 'subvol';
    if (!$name) {
        my $n = 1;
        $n++ while -d $scfg->{path} . "/images/$vmid/subvol-$vmid-disk-$n.subvol";
        $name = "subvol-$vmid-disk-$n.subvol";
    }
    my $volname = "$vmid/$name";
    my $ds = _dataset($scfg, $volname);
    my $mountpoint = $class->filesystem_path($scfg, $volname);
    if ($size) { ($size) = $size =~ /^(\d+)$/ or die "invalid size\n"; }
    # -p: the intermediate <zfsroot>/images[/<vmid>] datasets do not exist on a
    # fresh storage and zfs refuses to create a child without its parent.
    my @args = ('create', '-p', '-o', "mountpoint=$mountpoint");
    # alloc_image receives KiB (volume_resize receives bytes).
    push @args, ('-o', "refquota=${size}K") if $size;
    _run([@args, $ds]);
    return $volname;
}

sub free_image {
    my ($class, $storeid, $scfg, $volname) = @_;
    my $ds = _dataset($scfg, $volname);
    _run(['destroy', '-r', '-f', $ds]);
    my ($mnt) = $class->filesystem_path($scfg, $volname);
    rmdir($mnt); # the mountpoint zfs may leave behind; only an empty one goes
    # Like the dir storage, leave nothing behind for a vmid without volumes.
    my (undef, undef, $vmid) = $class->parse_volname($volname);
    my $dir = "$scfg->{path}/images/$vmid";
    _run(['destroy', $ds =~ s!/[^/]+$!!r]) if -d $dir && !_readdir($dir);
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

sub list_images {
    my ($class, $storeid, $scfg, $vmid, $vollist, $cache) = @_;
    my $dir = $scfg->{path} . '/images';
    my $res = [];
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
    ($snap) = $snap =~ /^([A-Za-z0-9_-]+)$/ or die "invalid snapshot name\n";
    my $ds = _dataset($scfg, $volname);
    _run(['snapshot', $ds . '@' . $snap]);
    return 1;
}

sub volume_snapshot_delete {
    my ($class, $scfg, $storeid, $volname, $snap) = @_;
    ($snap) = $snap =~ /^([A-Za-z0-9_-]+)$/ or die "invalid snapshot name\n";
    my $ds = _dataset($scfg, $volname);
    _run(['destroy', $ds . '@' . $snap]);
    return 1;
}

sub volume_snapshot_rollback {
    my ($class, $scfg, $storeid, $volname, $snap) = @_;
    ($snap) = $snap =~ /^([A-Za-z0-9_-]+)$/ or die "invalid snapshot name\n";
    my $ds = _dataset($scfg, $volname);
    _run(['rollback', '-r', $ds . '@' . $snap]);
    return 1;
}

sub volume_snapshot_info {
    my ($class, $scfg, $storeid, $volname) = @_;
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
    my $info = $class->volume_snapshot_info($scfg, $storeid, $volname);
    return defined($info->{$snap}) ? 1 : 0;
}

sub volume_has_feature {
    my ($class, $scfg, $feature, $storeid, $volname, $snapname, $running, $opts) = @_;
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
    # PVE::Tools::df is not in @EXPORT_OK: call it fully qualified.
    my $res = PVE::Tools::df($path, 2) // die "cannot stat the filesystem of $path\n";
    # PVE::Storage::storage_info expects a LIST (total, avail, used, active).
    return ($res->{total}, $res->{avail}, $res->{used}, 1);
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
    # No mount here: this hook also runs from the lxc-start pre-start hook,
    # whose AppArmor profile forbids mounting a ZFS filesystem (denied with
    # flags "rw, noatime" for every volume). Datasets are mounted when they
    # are created and at boot by zfs-mount.service (zfs mount -a); a volume
    # found unmounted at start is reported by activate_volume.
    return 1;
}

1;
