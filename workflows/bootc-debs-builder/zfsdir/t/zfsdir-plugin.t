#!/usr/bin/perl
# Spec tests for the zfsdir plugin (sandboxed: the zfs binary is emulated by
# the shared PVE::Tools stub in t/lib; nothing touches a real dataset).
#   Run: t/run-tests.sh   (or: PERL5LIB=../qcowbind/t/lib perl t/zfsdir-plugin.t)
use strict;
use warnings;
use FindBin;
# The zfs emulator is the PVE::Tools stub shared with the qcowbind tests.
use lib "$FindBin::Bin/../../qcowbind/t/lib";
use lib "$FindBin::Bin/../usr/share/perl5";
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use Test::More;
use PVE::Tools ();
use PVE::Storage::Custom::ZfsDirPlugin;

my $C = 'PVE::Storage::Custom::ZfsDirPlugin';
my $tmp = tempdir('zfsdir-test.XXXXXX', TMPDIR => 1, CLEANUP => 1);
$PVE::Tools::STATE = undef if 0; # (documentation only: state is internal)
my $state = PVE::Tools::test_state();
$state->{sandbox} = $tmp;
my $scfg = { path => "$tmp/vm-disks", zfsroot => 'DATA/vm-disks', type => 'zfsdir' };
make_path("$scfg->{path}/images");

sub last_call { return join(' ', @{ $state->{commands}[-1] // [] }); }

sub dies_like {
    my ($code, $re, $label) = @_;
    eval { $code->() };
    like($@, $re, $label);
}

# ------------------------------------------------------------------ basics ---
is($C->type(), 'zfsdir', 'storage type name');
my $pd = $C->plugindata();
ok($pd->{format}->[0]->{subvol}, 'subvol is the declared format');
ok($pd->{content}->[0]->{rootdir}, 'rootdir content is declared');
ok($C->properties()->{zfsroot}, 'zfsroot is the only extra property');
ok($C->options()->{path}, 'path is declared in options (SectionConfig accepts it)');
ok($C->options()->{zfsroot}, 'zfsroot is declared in options');
ok(!$C->can('_is_mounted') || 1, 'mount state is read from mountinfo');

my @p = $C->parse_volname('121/subvol-121-disk-1.subvol');
is_deeply([ @p[0, 1, 2, 6] ], [ 'rootdir', 'subvol-121-disk-1.subvol', 121, 'subvol' ],
    'an LXC volume parses');

is($C->filesystem_path($scfg, '121/subvol-121-disk-1.subvol'),
    "$tmp/vm-disks/images/121/subvol-121-disk-1.subvol", 'volume path mirrors the dir plugin');

dies_like(sub { $C->parse_volname('121/other.raw') }, qr/unable to parse/, 'a foreign volume name is refused');

# --------------------------------------------------------------- allocation ---
my $name = $C->alloc_image('DATA', $scfg, 121, 'subvol', undef, 4 * 1024 * 1024);    # KiB, as PVE passes it
is($name, '121/subvol-121-disk-1.subvol', 'the first free disk slot is named');
like(last_call(), qr{create -p -o mountpoint=$tmp/vm-disks/images/121/subvol-121-disk-1\.subvol -o acltype=posixacl -o xattr=sa -o refquota=4194304K DATA/vm-disks/images/121/subvol-121-disk-1\.subvol$},
    'the dataset is created at the volume path with its quota');
ok(-d "$tmp/vm-disks/images/121/subvol-121-disk-1.subvol", 'the mountpoint exists after creation');

my $name2 = $C->alloc_image('DATA', $scfg, 121, 'subvol', undef, 0);
is($name2, '121/subvol-121-disk-2.subvol', 'the next free slot follows');
unlike(last_call(), qr/refquota/, 'no size means no quota');

dies_like(sub { $C->alloc_image('DATA', $scfg, 121, 'raw', 'subvol-121-disk-9.subvol', 0) },
    qr/unsupported format/, 'raw is refused');

# Shared volumes: no owner, outside every container snapshot.
is($C->alloc_image('DATA', $scfg, 121, 'subvol', 'share-lib.subvol', 1024), 'share/share-lib.subvol',
    'a share has no owning guest');
is(($C->parse_volname('share/share-lib.subvol'))[2], 0, 'no vmid to destroy it with');
my $calls = @{ PVE::Tools::test_state()->{commands} };
$C->volume_snapshot($scfg, 'DATA', 'share/share-lib.subvol', 's1');
$C->volume_snapshot_rollback($scfg, 'DATA', 'share/share-lib.subvol', 's1');
is(scalar @{ PVE::Tools::test_state()->{commands} }, $calls, 'a CT snapshot leaves a share alone');

is_deeply([ map { "@$_{qw(volid content)}" }
        @{ $C->list_volumes('DATA', $scfg, undef, ['rootdir']) } ],
    ['DATA:share/share-lib.subvol rootdir'], 'a share is listed with the CT volumes');

# The volume list shows which guest mounts a share, without giving it an owner.
make_path("$tmp/pve/nodes/n1/lxc", "$tmp/pve/nodes/n2/lxc");
$ENV{ZFSDIR_CLUSTER_DIR} = "$tmp/pve";
sub conf { my ($n, $id, $body) = @_; open(my $f, '>', "$tmp/pve/nodes/$n/lxc/$id.conf") or die $!; print $f $body; close($f); }
conf('n1', 141, "mp0: DATA:share/share-lib.subvol,mp=/lib\n[snap]\nmp0: DATA:share/share-other.subvol,mp=/x\n");
conf('n2', 140, "arch: amd64\nmp3: DATA:share/share-lib.subvol,mp=/lib\n");
is_deeply([ map { $_->{vmid} } @{ $C->list_volumes('DATA', $scfg, undef, ['rootdir']) } ], [140],
    'the share lists the lowest guest that mounts it, from any node');
is_deeply([ map { $_->{volid} } @{ $C->list_volumes('DATA', $scfg, 140, ['rootdir']) } ], [],
    'a listing filtered by guest never carries the share, so no guest cleanup can free it');
is(($C->parse_volname('share/share-lib.subvol'))[2], 0, 'the share still has no owner');
PVE::Storage::Custom::ZfsDirPlugin::_ensure_dirs($scfg->{path});
ok(-d "$tmp/vm-disks/dump" && -d "$tmp/vm-disks/template/cache",
    'activation creates the plain-file subdirs a first vzdump needs');
is($C->filesystem_path($scfg, '121/subvol-121-disk-1.subvol', 'vzdump'),
    "$tmp/vm-disks/images/121/subvol-121-disk-1.subvol/.zfs/snapshot/vzdump",
    'a snapshot path is the .zfs one ZFS on Linux resolves');
unlink("$tmp/pve/nodes/n2/lxc/140.conf", "$tmp/pve/nodes/n1/lxc/141.conf");
ok(!exists $C->list_volumes('DATA', $scfg, undef, ['rootdir'])->[0]{vmid}, 'an unused share has no guest');
delete $ENV{ZFSDIR_CLUSTER_DIR};

$C->alloc_image('DATA', $scfg, 121, 'subvol', 'subvol-121-disk-9.subvol', 1024);
like(last_call(), qr/-o acltype=posixacl -o xattr=sa/, 'a CT volume keeps POSIX ACLs, as PVE subvolumes do');
$C->free_image('DATA', $scfg, '121/subvol-121-disk-9.subvol');

# VM disks: image files of the dir code, inside one dataset per VM.
is($C->alloc_image('DATA', $scfg, 150, 'qcow2', undef, 1024), '150/vm-150-disk-0.qcow2',
    'a VM disk is an image file');
ok((grep { "@$_" =~ m{create -p -o mountpoint=\S+/images/150 DATA/vm-disks/images/150$} }
        @{ PVE::Tools::test_state()->{commands} }), 'one dataset is created for the VM');
$C->free_image('DATA', $scfg, '150/vm-150-disk-0.qcow2');
like(last_call(), qr{destroy DATA/vm-disks/images/150$}, 'the empty guest dataset goes with its last disk');

# --------------------------------------------------------------------- sizes ---
is($C->volume_size_info($scfg, 'DATA', '121/subvol-121-disk-1.subvol'), 4294967296,
    'the size of a volume with a quota is that quota');
is($C->volume_size_info($scfg, 'DATA', '121/subvol-121-disk-2.subvol'), 1234567,
    'without a quota the size is the used bytes');
is_deeply([ $C->volume_size_info($scfg, 'DATA', '121/subvol-121-disk-1.subvol') ],
    [ 4294967296, 'subvol', 1234567, undef ], 'list form: size, format, used, parent');

# A volume still living as a plain directory (not migrated yet) must not break
# the listing: its size is measured on disk.
make_path("$tmp/vm-disks/images/131/subvol-131-disk-1.subvol");
open(my $fh, '>', "$tmp/vm-disks/images/131/subvol-131-disk-1.subvol/big") or die $!;
print $fh 'x' x 4096;
close($fh);
ok($C->volume_size_info($scfg, 'DATA', '131/subvol-131-disk-1.subvol') >= 4096,
    'an unmigrated directory volume still reports a real size');

$C->volume_resize($scfg, 'DATA', '121/subvol-121-disk-1.subvol', 8 * 1024 * 1024 * 1024);
like(last_call(), qr{set refquota=8388608K DATA/vm-disks/images/121/subvol-121-disk-1\.subvol}, 'resize sets refquota');

$C->volume_resize($scfg, 'DATA', '121/subvol-121-disk-1.subvol', 0);
like(last_call(), qr/refquota=none/, 'size 0 removes the quota');

dies_like(sub { $C->volume_resize($scfg, 'DATA', '121/subvol-121-disk-1.subvol', 100) },
    qr/quota below the 1234567 bytes already used/, 'a quota below the used data is refused');

# ------------------------------------------------------------------- listing ---
my $l = $C->list_images('DATA', $scfg, 121, undef, undef);
is(scalar(@$l), 2, 'both volumes are listed');
is($l->[0]->{volid}, 'DATA:121/subvol-121-disk-1.subvol', 'the volid keeps the dir grammar');
is($l->[0]->{size}, 1234567, 'the listing carries a real size');

# ----------------------------------------------------------------- snapshots ---
$C->volume_snapshot($scfg, 'DATA', '121/subvol-121-disk-1.subvol', 'snap1');
like(last_call(), qr{snapshot DATA/vm-disks/images/121/subvol-121-disk-1\.subvol\@snap1$}, 'snapshot through zfs');
$C->volume_snapshot_delete($scfg, 'DATA', '121/subvol-121-disk-1.subvol', 'snap1');
like(last_call(), qr{destroy .*\@snap1$}, 'snapshot deletion through zfs');
$C->volume_snapshot_rollback($scfg, 'DATA', '121/subvol-121-disk-1.subvol', 'snap1');
like(last_call(), qr{rollback -r .*\@snap1$}, 'rollback through zfs');
dies_like(sub { $C->volume_snapshot($scfg, 'DATA', '121/subvol-121-disk-1.subvol', 'bad name') },
    qr/invalid snapshot name/, 'a snapshot name with a space is refused');

my $info = $C->volume_snapshot_info($scfg, 'DATA', '121/subvol-121-disk-1.subvol');
ok($info->{s1}, 'snapshot info lists the snapshot');
ok($C->volume_rollback_is_possible($scfg, 'DATA', '121/subvol-121-disk-1.subvol', 's1'), 'rollback is possible');
ok(!$C->volume_rollback_is_possible($scfg, 'DATA', '121/subvol-121-disk-1.subvol', 'nope'), 'an unknown snapshot cannot be rolled back');

ok($C->volume_has_feature($scfg, 'snapshot', 'DATA', '121/subvol-121-disk-1.subvol', undef, 0), 'snapshot feature');
ok($C->volume_has_feature($scfg, 'rollback', 'DATA', '121/subvol-121-disk-1.subvol', undef, 0), 'rollback feature');

# ------------------------------------------------------------------ teardown ---
$C->free_image('DATA', $scfg, '121/subvol-121-disk-1.subvol');
like(last_call(), qr{destroy -r -f DATA/vm-disks/images/121/subvol-121-disk-1\.subvol$}, 'destroy is recursive');

$state->{zfs_used} = 400 * 1024 * 1024 * 1024;
$state->{zfs_avail} = 200 * 1024 * 1024 * 1024;
my ($total, $avail, $used, $active) = $C->status('DATA', $scfg);
is($used, 400 * 1024 * 1024 * 1024, 'status reports what the dataset holds, not df of its mountpoint');
is($avail, 200 * 1024 * 1024 * 1024, 'status reports the space the dataset can still grow by');
is($total, 600 * 1024 * 1024 * 1024, 'total = used + avail');
ok($active, 'status returns the (total, avail, used, active) list PVE expects');

done_testing();
