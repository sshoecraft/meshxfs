package PVE::Storage::Custom::MXFSPlugin;

use strict;
use warnings;
use File::Path;

use PVE::Tools qw(run_command);
use PVE::ProcFSTools;
use PVE::Storage::Plugin;
use PVE::JSONSchema qw(get_standard_option);

use base qw(PVE::Storage::Plugin);

# PVE Custom Storage Plugin API version
# Must be between (APIVER - APIAGE) and APIVER.
# PVE warns if api() != APIVER ("implementing an older storage API"), so
# return the exact APIVER when it falls within the range this plugin was
# verified on: PVE 8 (APIVER 10) through PVE 9.2 (APIVER 16, APIAGE 7).
# Every bump from 11 to 16 is backward compatible and touches no method this
# plugin overrides: activate_volume's activation hints, on_update_hook_full,
# get_identity, volume_resize's snapname, volume_snapshot_info's
# virtual-size, the volume name and format helpers.  A newer PVE gets the
# newest verified version, which it still loads with that notice.
sub api {
    my $pve_apiver = eval { PVE::Storage::APIVER() };
    if (defined $pve_apiver) {
        return $pve_apiver if $pve_apiver >= 10 && $pve_apiver <= 16;
        return 16 if $pve_apiver > 16;
    }
    return 10;
}

# Helper functions

# Do two paths name the same block device?  The configured blockdevice is
# usually a stable name (/dev/disk/by-path/..., /dev/disk/by-id/...) while
# /proc/mounts records the kernel name (/dev/sda), so comparing the strings
# never matches: the storage then reads as inactive and every activation
# mounts it again on top of itself.  Compare device numbers instead.
sub mxfs_same_device {
    my ($dev1, $dev2) = @_;

    return 1 if $dev1 eq $dev2;
    return 0 if !-b $dev1 || !-b $dev2;
    my $rdev1 = (stat($dev1))[6];
    my $rdev2 = (stat($dev2))[6];
    return defined($rdev1) && defined($rdev2) && $rdev1 == $rdev2;
}

sub mxfs_is_mounted {
    my ($device, $mountpoint, $mountdata) = @_;

    $mountdata = PVE::ProcFSTools::parse_proc_mounts() if !$mountdata;
    return $mountpoint if grep {
        $_->[2] eq 'mxfs'
            && mxfs_same_device($_->[0], $device)
            && $_->[1] eq $mountpoint
    } @$mountdata;
    return undef;
}

# Check if device is mounted anywhere (returns mountpoint or undef)
sub mxfs_device_mounted_at {
    my ($device, $mountdata) = @_;

    $mountdata = PVE::ProcFSTools::parse_proc_mounts() if !$mountdata;
    for my $entry (@$mountdata) {
        if ($entry->[2] eq 'mxfs' && mxfs_same_device($entry->[0], $device)) {
            return $entry->[1];
        }
    }
    return undef;
}

# One activation of a device at a time.  Activation is a check of the mount
# table followed by mount(8), and pvestatd's status pass activates every
# storage while a pvesm or GUI call may be activating the same one: both found
# it unmounted and both mounted it, so the path held two mounts of the one
# filesystem, stacked, and one umount (Proxmox's deactivate, or an admin's)
# left the storage mounted.  The lock is keyed by the device's number, so two
# names for one device share it, and the mount table is read again once it is
# held.
my $mxfs_lock_dir = '/run/mxfs';
# How long an activation waits for another one's mount.  The longest wait a
# mount makes by design is the bootstrap's heartbeat-table scan, one dead
# window (62 s on a DRBD or shared attachment, dlm/disklock.h), on top of the
# ~5 s every mount takes; twice that.  A waiter that runs out fails its
# activation and leaves the other one's mount alone.
my $mxfs_activate_wait_s = 134;
sub mxfs_activation_lock {
    my ($device) = @_;

    my $rdev = -b $device ? (stat($device))[6] : undef;
    my $key = defined($rdev) ? "dev$rdev" : ($device =~ s/[^A-Za-z0-9_.-]/_/gr);
    return "$mxfs_lock_dir/activate-$key.lock";
}

sub mxfs_mount {
    my ($device, $mountpoint, $options) = @_;

    my $cmd = ['/bin/mount', '-t', 'mxfs', $device, $mountpoint];
    if ($options) {
        push @$cmd, '-o', $options;
    }

    run_command($cmd, errmsg => "mount error");
}

# The marker `mxfs_admin offline` left for this device, or undef.  An admin
# took the volume out of service on this node (to reload the module, say), and
# only `mxfs_admin online` brings it back: mounting it here, or loading the
# module for it, is exactly what the maintenance keeps out.  Matched by the
# names the admin used and, for a device renamed since (sdc to sdd across a
# boot), by the volume's UUID.
my $mxfs_offline_dir = '/var/lib/mxfs/offline';
sub mxfs_offline_marker {
    my ($device) = @_;

    opendir(my $dh, $mxfs_offline_dir) or return undef;
    my @names = grep { !/^\./ } readdir($dh);
    closedir($dh);
    return undef if !@names;
    my $uuid;
    for my $name (@names) {
        open(my $fh, '<', "$mxfs_offline_dir/$name") or next;
        my %mark = map { chomp; split(/=/, $_, 2) } grep { /=/ } <$fh>;
        close($fh);
        return $name if ($mark{device} && mxfs_same_device($mark{device}, $device))
            || ($mark{realdev} && mxfs_same_device($mark{realdev}, $device));
        if (!defined($uuid)) {
            $uuid = '';
            eval {
                run_command(['mxfs_admin', '-u', $device], timeout => 10, outfunc => sub {
                    $uuid = $1 if $_[0] =~ /^UUID = (\S+)/;
                }, errfunc => sub {});
            };
        }
        return $name if $uuid ne '' && $uuid eq $name;
    }
    return undef;
}

sub mxfs_ensure_module {
    my $loaded = 0;
    if (open(my $fh, '<', '/proc/modules')) {
        while (<$fh>) {
            if (/^mxfs\s/) {
                $loaded = 1;
                last;
            }
        }
        close($fh);
    }
    if (!$loaded) {
        run_command(['/sbin/modprobe', 'mxfs'], errmsg => "modprobe mxfs failed");
    }
}

# Configuration

sub type {
    return 'mxfs';
}

sub plugindata {
    return {
        content => [
            {
                images => 1,
                rootdir => 1,
                vztmpl => 1,
                iso => 1,
                backup => 1,
                snippets => 1,
                import => 1,
            },
            { images => 1, rootdir => 1 },
        ],
        format => [{ raw => 1, qcow2 => 1, vmdk => 1 }, 'raw'],
        'sensitive-properties' => {},
    };
}

sub properties {
    return {
        blockdevice => {
            description => "Block device path (e.g. /dev/sdb).",
            type => 'string',
        },
    };
}

sub options {
    return {
        path => { fixed => 1 },
        'content-dirs' => { optional => 1 },
        blockdevice => { fixed => 1 },
        nodes => { optional => 1 },
        shared => { optional => 1 },
        disable => { optional => 1 },
        'prune-backups' => { optional => 1 },
        'max-protected-backups' => { optional => 1 },
        content => { optional => 1 },
        format => { optional => 1 },
        options => { optional => 1 },
        'create-base-path' => { optional => 1 },
        'create-subdirs' => { optional => 1 },
        bwlimit => { optional => 1 },
        preallocation => { optional => 1 },
    };
}

sub check_config {
    my ($class, $sectionId, $config, $create, $skipSchemaCheck) = @_;

    $config->{path} = "/mnt/pve/$sectionId" if $create && !$config->{path};
    $config->{shared} = 1 if $create;

    return $class->SUPER::check_config($sectionId, $config, $create, $skipSchemaCheck);
}

# Storage implementation

sub status {
    my ($class, $storeid, $scfg, $cache) = @_;

    $cache->{mountdata} = PVE::ProcFSTools::parse_proc_mounts()
        if !$cache->{mountdata};

    my $path = $scfg->{path};
    my $device = $scfg->{blockdevice};

    return undef if !mxfs_is_mounted($device, $path, $cache->{mountdata});

    return $class->SUPER::status($storeid, $scfg, $cache);
}

sub activate_storage {
    my ($class, $storeid, $scfg, $cache) = @_;

    $cache->{mountdata} = PVE::ProcFSTools::parse_proc_mounts()
        if !$cache->{mountdata};

    my $path = $scfg->{path};
    my $device = $scfg->{blockdevice};

    if (!mxfs_is_mounted($device, $path, $cache->{mountdata})) {
        mkpath($mxfs_lock_dir);
        PVE::Tools::lock_file(mxfs_activation_lock($device), $mxfs_activate_wait_s, sub {
            # another activation may have mounted it while this one waited
            $cache->{mountdata} = PVE::ProcFSTools::parse_proc_mounts();
            return if mxfs_is_mounted($device, $path, $cache->{mountdata});

            die "storage '$storeid' is offline on this node (mxfs_admin offline); "
                . "mxfs_admin online $device brings it back\n"
                if mxfs_offline_marker($device);

            mxfs_ensure_module();

            # If device is mounted at a different path (e.g. stale mount from
            # before config removal), unmount it first so we can remount at
            # the correct path.
            my $stale = mxfs_device_mounted_at($device, $cache->{mountdata});
            if ($stale) {
                run_command(['/bin/umount', $stale],
                            errmsg => "unmount stale $stale");
                # Refresh mount data after unmount
                $cache->{mountdata} = PVE::ProcFSTools::parse_proc_mounts();
            }

            $class->config_aware_base_mkdir($scfg, $path);

            die "unable to activate storage '$storeid' - "
                . "directory '$path' does not exist\n"
                if !-d $path;

            die "unable to activate storage '$storeid' - "
                . "block device '$device' does not exist\n"
                if !-b $device;

            mxfs_mount($device, $path, $scfg->{options});
            # Proxmox's storage_info passes this same $cache to status() right
            # after this activation, and the table read above predates the
            # mount: left as it was, the pvesm status that mounted the storage
            # reported it inactive.
            $cache->{mountdata} = PVE::ProcFSTools::parse_proc_mounts(); # post-mount refresh
        });
        die $@ if $@;
    }

    $class->SUPER::activate_storage($storeid, $scfg, $cache);
}

sub deactivate_storage {
    my ($class, $storeid, $scfg, $cache) = @_;

    $cache->{mountdata} = PVE::ProcFSTools::parse_proc_mounts()
        if !$cache->{mountdata};

    my $path = $scfg->{path};
    my $device = $scfg->{blockdevice};

    if (mxfs_is_mounted($device, $path, $cache->{mountdata})) {
        my $cmd = ['/bin/umount', $path];
        run_command($cmd, errmsg => 'umount error');
    }
}

sub check_connection {
    my ($class, $storeid, $scfg) = @_;

    my $device = $scfg->{blockdevice};

    # Check that the block device exists and is accessible
    return 0 if !-b $device;
    return 1;
}

# Delegate volume operations to DirPlugin

sub get_volume_notes {
    my $class = shift;
    PVE::Storage::DirPlugin::get_volume_notes($class, @_);
}

sub update_volume_notes {
    my $class = shift;
    PVE::Storage::DirPlugin::update_volume_notes($class, @_);
}

sub get_volume_attribute {
    return PVE::Storage::DirPlugin::get_volume_attribute(@_);
}

sub update_volume_attribute {
    return PVE::Storage::DirPlugin::update_volume_attribute(@_);
}

sub get_import_metadata {
    return PVE::Storage::DirPlugin::get_import_metadata(@_);
}

1;
