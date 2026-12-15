package PVE::Storage::Custom::DirSizePlugin;

# ---------------------------------------------------------------------------
# A dir storage whose volume sizes are real.
#
# PVE's built-in dir plugin answers 0 bytes for every directory volume
# (PVE::Storage::Plugin::file_size_info returns (0, 'subvol', ...) for a
# directory), so a container mount point hosted on a dir storage shows 0 B in
# the GUI while it holds gigabytes. The size is not missing from the disk: it
# is simply never measured, because a directory has no st_size of its own.
#
# This plugin inherits every behaviour of the dir plugin and only measures the
# directory (du -sb) when a size is asked for or a volume is listed. The
# storage keeps its id and its volumes, so existing container configs stay
# valid; the same directory tree is served, with a truthful Size column.
#
# Cost: du walks the subtree, which is why PVE core never does it. The walk is
# bounded by a timeout; past it the volume reports its previous behaviour (0)
# instead of hanging the storage listing.
# ---------------------------------------------------------------------------

use strict;
use warnings;

use PVE::Tools qw(run_command);
use PVE::Storage::Plugin;
use PVE::Storage::DirPlugin;

use base qw(PVE::Storage::DirPlugin);

my $DU_TIMEOUT = 10;

sub api {
    return 15;
}

sub type {
    return 'dirsize';
}

# SectionConfig keeps ONE property list for every storage type and refuses a
# second definition of the same name, so this subclass declares no property of
# its own: the built-in dir plugin already defines path, content, bwlimit and
# the rest, and the inherited options() are what this type accepts.
sub properties {
    return {};
}

# Bytes actually held by a directory volume (du -sb: same measure as st_size
# for a file, so a directory and a file volume report on the same scale).
sub _dir_size {
    my ($path, $timeout) = @_;
    return 0 if !-d $path;
    my $out = '';
    eval {
        run_command(['/usr/bin/du', '-sb', '--', $path],
            timeout => $timeout // $DU_TIMEOUT,
            outfunc => sub { $out .= $_[0] });
    };
    return $1 if $out =~ /^\s*(\d+)/;
    return 0;
}

sub volume_size_info {
    my ($class, $scfg, $storeid, $volname, $timeout) = @_;
    my $path = $class->filesystem_path($scfg, $volname);
    my $format = ($class->parse_volname($volname))[6];
    return PVE::Storage::Plugin::file_size_info($path, $timeout, $format) if !-d $path;
    my $size = _dir_size($path, $timeout);
    my $ctime = (stat($path))[10] // 0;
    return wantarray ? ($size, 'subvol', 0, undef, $ctime) : $size;
}

# list_images measures through file_size_info directly, so the size has to be
# corrected here too or the listing keeps showing 0 B.
sub list_images {
    my ($class, $storeid, $scfg, $vmid, $vollist, $cache) = @_;
    my $res = $class->SUPER::list_images($storeid, $scfg, $vmid, $vollist, $cache);
    for my $item (@$res) {
        next if ($item->{format} // '') ne 'subvol';
        (my $volname = $item->{volid}) =~ s/^[^:]+://;
        my $path = $class->filesystem_path($scfg, $volname);
        next if !-d $path;
        $item->{size} = _dir_size($path);
        $item->{used} = 0;
    }
    return $res;
}

1;
