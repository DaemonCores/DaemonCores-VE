# PVE::Tools stub — sandboxed spec tests for the qcowbind plugin.
# Emulates the handful of PVE::Tools functions the plugin uses, recording
# every command in a global list the test can assert against.
package PVE::Tools;

use strict;
use warnings;
use File::Path ();
use JSON::PP ();
use Exporter 'import';
our @EXPORT_OK = qw(run_command file_read_firstline df);

# Test-visible state (also reachable through PVE::Tools::test_state()).
my $STATE = {
    commands => [],       # every argv handed to run_command
    sizes    => {},       # qemu-image virtual sizes, keyed by file
    mounts   => {},       # mountpoint -> device (findmnt semantics)
    nbds     => {},       # /dev/nbdX -> held?
    failures => {},       # argv[0] -> die when invoked
};

sub test_state { return $STATE; }

my $GB = 1024 * 1024 * 1024;

sub _basename { my ($p) = @_; $p =~ s{^.*/}{}; return $p; }

sub run_command {
    my ($cmd, %opts) = @_;
    my @argv = ref($cmd) ? @$cmd : ($cmd);
    push @{ $STATE->{commands} }, [@argv];
    my $bin = _basename($argv[0] // '');
    die $opts{errmsg} . "\n" if exists $STATE->{failures}{$bin};

    if ($bin eq 'qemu-img') {
        my $op = $argv[1];
        if ($op eq 'info') {
            my ($file) = grep { m/[\/]/ } @argv[2 .. $#argv];
            $file //= '';
            my $size = $STATE->{sizes}{$file} // 10 * $GB;
            my $out = JSON::PP->new->encode({ 'virtual-size' => $size });
            if ($opts{outfunc}) { $opts{outfunc}->($out); return 1; }
            return $out;
        }
        if ($op eq 'resize') {
            my ($file, $size) = ($argv[2], $argv[3]);
            $STATE->{sizes}{$file} = int($size);
            return 1;
        }
        if ($op eq 'convert') {
            my ($src, $dst) = ($argv[-2], $argv[-1]);
            $STATE->{sizes}{$dst} = int($STATE->{sizes}{$src} // 10 * $GB);
            open(my $fh, '>', $dst) or die "convert: cannot create $dst\n";
            close($fh);
            return 1;
        }
        if ($op eq 'create') {
            my ($file, $size) = ($argv[-2], $argv[-1]);
            $STATE->{sizes}{$file} = int($size);
            open(my $fh, '>', $file) or die "create: cannot create $file\n";
            close($fh);
            return 1;
        }
        die "qemu-img: unknown op '$op'";
    }

    # The zfsdir plugin (workflows/bootc-debs-builder/zfsdir) drives the real
    # zfs CLI: emulate the verbs it uses. Dataset state lives in the sandbox
    # only (mountpoints under the test's temp dir).
    if ($bin eq 'zfs') {
        my $op = $argv[1] // '';
        my %opt = map { split(/=/, $_, 2) } grep { /=/ } @argv;
        my $ds = $argv[-1] // '';
        my $emit = sub { $opts{outfunc}->($_[0]) if $opts{outfunc}; };
        if ($op eq 'get') {
            my $prop = $argv[5] // '';
            $emit->('filesystem') if $prop eq 'type';
            $emit->('yes') if $prop eq 'mounted';
            $emit->($STATE->{zfs_used} // '1234567') if $prop eq 'used';
            $emit->($STATE->{zfs_avail} // '9876543') if $prop eq 'avail';
            if ($prop eq 'refquota,used') {    # one call per output line, bytes
                my $q = $STATE->{zfs_quota}{$ds} // 0;
                $emit->($q =~ /^(\d+)K$/ ? $1 * 1024 : 0);
                $emit->($STATE->{zfs_used} // '1234567');
            }
            return 1;
        }
        if ($op eq 'create') {
            my $mp = $opt{mountpoint} // '';
            if ($mp ne '') {
                File::Path::make_path($mp);
                $STATE->{zfs_mountpoints}{$ds} = $mp;
            }
            $STATE->{zfs_quota}{$ds} = $opt{refquota} if defined $opt{refquota};
            return 1;
        }
        if ($op eq 'destroy') {
            my $mp = $STATE->{zfs_mountpoints}{$ds};
            rmdir($mp) if defined($mp) && $mp =~ m{^\Q$STATE->{sandbox}\E};
            return 1;
        }
        if ($op eq 'set') {
            my ($kv) = grep { /=/ } @argv[2 .. $#argv];
            my ($k, $v) = split(/=/, $kv // '', 2);
            $STATE->{zfs_quota}{$ds} = $v if ($k // '') eq 'refquota';
            return 1;
        }
        if ($op eq 'list') {
            # A guest dataset exists only once it was created.
            die "cannot open '$ds': dataset does not exist\n"
                if $ds =~ m{/images/\d+$} && !$STATE->{zfs_mountpoints}{$ds};
            $emit->("$ds\@s1 4096 1700000000\n");
            return 1;
        }
        return 1;
    }
    if ($bin eq 'qemu-nbd') {
        my $arg = $argv[1] // '';
        if ($arg =~ m/--connect=(\/dev\/nbd\d+)/) {
            $STATE->{nbds}{$1} = 1;
        } elsif ($arg eq '--disconnect') {
            $STATE->{nbds}{$argv[2]} = 0;
        }
        return 1;
    }
    if ($bin eq 'mount') {
        $STATE->{mounts}{$argv[2]} = $argv[1];
        return 1;
    }
    if ($bin eq 'umount') {
        delete $STATE->{mounts}{$argv[1]};
        return 1;
    }
    if ($bin eq 'findmnt') {
        my $target = $argv[-1];
        return 1 if exists $STATE->{mounts}{$target};
        return 10; # PVE dies with errmsg; not used in tests
    }
    if ($bin eq 'fuser') {
        return 0;
    }
    if ($bin eq 'mv') {
        my ($src, $dst) = ($argv[-2], $argv[-1]);
        $STATE->{sizes}{$dst} = $STATE->{sizes}{$src};
        rename($src, $dst) or die "mv: $src -> $dst: $!\n";
        return 1;
    }
    return 1;
}

sub file_read_firstline {
    my ($file) = @_;
    open(my $fh, '<', $file) or return undef;
    my $l = <$fh>;
    close($fh);
    return $l;
}

sub df {
    my ($path) = @_;
    return undef if !-d $path;
    return { total => 100 * $GB, used => 10 * $GB, avail => 90 * $GB };
}

1;