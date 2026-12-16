# PVE::Storage::Plugin stub — sandboxed spec tests for qcowbind.
# Only what the plugin needs: a blessed base class with the default
# list_volumes and the standard option helpers.
package PVE::Storage::Plugin;

use strict;
use warnings;
use base qw(Exporter);
our @EXPORT_OK = qw();

sub new { return bless {}, shift; }

sub list_volumes {
    my ($class, $storeid, $scfg, $vmid, $content_types) = @_;
    return [];
}

# The file-content grammar of the real base class (dir layout), enough for a
# plugin that delegates everything but its own volume types.
sub parse_volname {
    my ($class, $volname) = @_;
    if ($volname =~ m!^vztmpl/([^/]+\.tar\.gz)$!) {
        return ('vztmpl', $1, undef, undef, undef, undef, 'raw');
    } elsif ($volname =~ m!^backup/([^/]+)$!) {
        return ('backup', $1, undef, undef, undef, undef, 'raw');
    } elsif ($volname =~ m!^iso/([^/]+)$!) {
        return ('iso', $1, undef, undef, undef, undef, 'raw');
    } elsif ($volname =~ m!^snippets/([^/]+)$!) {
        return ('snippets', $1, undef, undef, undef, undef, 'raw');
    }
    if ($volname =~ m!^(\d+)/(vm-\d+-disk-\d+\.(raw|qcow2|vmdk))$!) {
        return ('images', $2, $1, undef, undef, 0, $3);
    }
    die "unable to parse directory volume name '$volname'\n";
}

sub filesystem_path {
    my ($class, $scfg, $volname, $snapname) = @_;
    my ($vtype, $name) = $class->parse_volname($volname);
    my %sub = (
        vztmpl => 'template/cache', backup => 'dump', iso => 'template/iso',
        snippets => 'snippets',
    );
    return "$scfg->{path}/$sub{$vtype}/$name";
}

# Image files, as the dir layout names them: <path>/images/<vmid>/<name>.
sub alloc_image {
    my ($class, $storeid, $scfg, $vmid, $fmt, $name, $size) = @_;
    $name //= "vm-$vmid-disk-0.$fmt";
    mkdir "$scfg->{path}/images/$vmid";
    open(my $fh, '>', "$scfg->{path}/images/$vmid/$name") or die "alloc: $!";
    close($fh);
    return "$vmid/$name";
}

sub free_image {
    my ($class, $storeid, $scfg, $volname) = @_;
    unlink "$scfg->{path}/images/$volname";
    return undef;
}

sub list_images { return []; }

sub volume_size_info {
    my ($class, $scfg, $storeid, $volname, $timeout) = @_;
    my $path = $class->filesystem_path($scfg, $volname);
    return -f $path ? -s $path : 0;
}

1;