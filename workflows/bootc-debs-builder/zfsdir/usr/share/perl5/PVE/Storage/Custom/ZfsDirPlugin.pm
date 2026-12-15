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

use PVE::Tools qw(run_command df);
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

sub plugindata {
    return {
        content => [{ images => 1, rootdir => 1 }, { rootdir => 1 }],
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
    run_command([_zfs(), @$args], outfunc => sub { $out .= $_[0] });
    $out =~ s/\s+$//;
    return $out;
}

sub _root {
    my ($scfg) = @_;
    my $root = $scfg->{zfsroot} // '';
    die "storage definition has no zfsroot\n" if $root eq '';
    return $root;
}

sub _dataset {
    my ($scfg, $volname) = @_;
    return _root($scfg) . '/images/' . $volname;
}

sub parse_volname {
    my ($class, $volname) = @_;

    if ($volname =~ m!^(\d+)/(subvol-\d+-disk-\d+\.subvol)$!) {
        return ('rootdir', $2, $1, undef, undef, 0, 'subvol');
    } elsif ($volname =~ m!^(\d+)/(vm-\d+-disk-\d+\.subvol)$!) {
        return ('images', $2, $1, undef, undef, 0, 'subvol');
    }
    die "unable to parse zfsdir volume name '$volname'\n";
}

sub filesystem_path {
    my ($class, $scfg, $volname, $snapname) = @_;
    my ($vtype, $name, $vmid) = $class->parse_volname($volname);
    my $path = $scfg->{path} . '/images/' . $vmid . '/' . $name;
    return $path . '@' . $snapname if defined($snapname);
    return $path;
}

sub path {
    my ($class, $scfg, $volname, $storeid, $snapname) = @_;
    return $class->filesystem_path($scfg, $volname, $snapname);
}

# ---------------------------------------------------------------- volumes ---

# Bytes actually held by the volume. 'used' (not 'usedbydataset') includes the
# snapshots, which is what an operator expects to see against the quota.
sub volume_size_info {
    my ($class, $scfg, $storeid, $volname, $timeout) = @_;
    my $ds = _dataset($scfg, $volname);
    my $used = _run(['get', '-Hp', '-o', 'value', 'used', $ds]);
    return 0 + ($used eq '-' ? 0 : $used);
}

sub volume_resize {
    my ($class, $scfg, $storeid, $volname, $size, $running, $snapname) = @_;
    die "cannot resize a snapshot\n" if defined($snapname);
    my $ds = _dataset($scfg, $volname);
    my $quota = $size ? int($size / 1024) . 'K' : 'none';
    if ($quota ne 'none') {
        my $used = 0 + _run(['get', '-Hp', '-o', 'value', 'used', $ds]);
        die "refusing a quota below the $used bytes already used\n" if $used > $size;
    }
    _run(['set', "refquota=$quota", $ds]);
    return 1;
}

sub alloc_image {
    my ($class, $storeid, $scfg, $vmid, $fmt, $name, $size) = @_;
    die "unsupported format '$fmt'\n" if defined($fmt) && $fmt ne 'subvol';
    if (!defined($name)) {
        my $n = 1;
        $n++ while -d $scfg->{path} . "/images/$vmid/subvol-$vmid-disk-$n.subvol";
        $name = "subvol-$vmid-disk-$n.subvol";
    }
    my $volname = "$vmid/$name";
    my $ds = _dataset($scfg, $volname);
    my $mountpoint = $scfg->{path} . "/images/$vmid/$name";
    my @args = ('create', '-o', "mountpoint=$mountpoint");
    push @args, ('-o', 'refquota=' . int($size / 1024) . 'K') if $size;
    _run([@args, $ds]);
    return $name;
}

sub free_image {
    my ($class, $storeid, $scfg, $volname) = @_;
    my $ds = _dataset($scfg, $volname);
    _run(['destroy', '-r', '-f', $ds]);
    return undef;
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
                size   => $class->volume_size_info($scfg, $storeid, $volname),
                vmid   => int($id),
            };
        }
    }
    return $res;
}

sub activate_volume {
    my ($class, $storeid, $scfg, $volname, $snapname, $cache) = @_;
    return 1 if defined($snapname);
    my $ds = _dataset($scfg, $volname);
    my $mounted = _run(['get', '-Hp', '-o', 'value', 'mounted', $ds]);
    _run(['mount', $ds]) if $mounted ne 'yes';
    return 1;
}

sub deactivate_volume {
    my ($class, $storeid, $scfg, $volname, $snapname, $cache) = @_;
    return 1;
}

# --------------------------------------------------------------- snapshots ---

sub volume_snapshot {
    my ($class, $scfg, $storeid, $volname, $snap) = @_;
    die "invalid snapshot name\n" if $snap !~ /^[A-Za-z0-9_-]+$/;
    my $ds = _dataset($scfg, $volname);
    _run(['snapshot', $ds . '@' . $snap]);
    return 1;
}

sub volume_snapshot_delete {
    my ($class, $scfg, $storeid, $volname, $snap) = @_;
    die "invalid snapshot name\n" if $snap !~ /^[A-Za-z0-9_-]+$/;
    my $ds = _dataset($scfg, $volname);
    _run(['destroy', $ds . '@' . $snap]);
    return 1;
}

sub volume_snapshot_rollback {
    my ($class, $scfg, $storeid, $volname, $snap) = @_;
    die "invalid snapshot name\n" if $snap !~ /^[A-Za-z0-9_-]+$/;
    my $ds = _dataset($scfg, $volname);
    _run(['rollback', '-r', $ds . '@' . $snap]);
    return 1;
}

sub volume_snapshot_info {
    my ($class, $scfg, $storeid, $volname) = @_;
    my $ds = _dataset($scfg, $volname);
    my $out = _run(['list', '-H', '-t', 'snapshot', '-o', 'name,used,creation', '-r', $ds]);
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
    my $res = df($path, 2);
    return { %$res, active => 1 };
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
    die "zfsroot '$scfg->{zfsroot}' is not a ZFS dataset\n" if $fstype ne 'filesystem';
    return 1;
}

1;
