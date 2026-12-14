#!/usr/bin/perl
use strict;
use warnings;
use Fcntl qw(O_CREAT O_NOFOLLOW O_RDWR F_SETFD FD_CLOEXEC LOCK_EX);
use File::Spec;
use FindBin;
use IO::Socket::INET;
use Time::HiRes qw(time sleep);
use POSIX qw(WNOHANG);
use Encode qw(decode FB_CROAK LEAVE_SRC);

# Pass user text only through stdin and the scrcpy control socket.
my ($adb, $serial, $server_port, $paste, $display) = @ARGV;
my $stream = defined($paste) && $paste eq 'ime';
my $get = defined($paste) && $paste eq 'get';
die "Select an authorized Android device.\n" unless @ARGV == ($stream ? 5 : 4) && length($serial);
die "Android Debug Bridge was not found.\n" unless $adb =~ m{^/} && -x $adb;
die "Unknown clipboard action.\n" unless $stream || $get || $paste eq 'paste' || $paste eq 'copy';
die "Invalid Android display.\n"
    if $stream && ($display !~ /\A[0-9]{1,10}\z/ || $display > 2147483647);
my @target;
if (defined $server_port) {
    die "ADB server port must be a number between 1 and 65535.\n"
        unless $server_port =~ /\A[0-9]{1,5}\z/ && $server_port >= 1 && $server_port <= 65535;
    push @target, '-H', '127.0.0.1', '-P', 0 + $server_port;
}
push @target, '-s', $serial;
binmode STDIN;
binmode STDOUT;
$| = 1;
my $max_text = 262130;
my $text = ($stream || $get) ? undef : (do { local $/; <STDIN> } // '');

sub validate_text {
    my ($value) = @_;
    die "Enter some text first.\n" unless length($value);
    die "Text exceeds the 262130-byte clipboard limit.\n" if length($value) > $max_text;
    eval { decode('UTF-8', $value, FB_CROAK | LEAVE_SRC); 1 } or die "Text is not valid UTF-8.\n";
}

validate_text($text) unless $stream || $get;

sub read_frame_bytes {
    my ($size, $allow_eof) = @_;
    my $data = '';
    while (length($data) < $size) {
        my $got = sysread(STDIN, $data, $size - length($data), length($data));
        return undef if defined($got) && !$got && !length($data) && $allow_eof;
        die "The viewer closed the text stream.\n" unless defined($got) && $got > 0;
    }
    return $data;
}

sub read_frame {
    my $header = read_frame_bytes(4, 1);
    return undef unless defined $header;
    my $size = unpack('N', $header);
    die "Invalid viewer input length.\n" unless $size >= 2 && $size <= $max_text + 1;
    return read_frame_bytes($size, 0);
}

my $frame = $stream ? read_frame() : undef;
exit 0 if $stream && !defined $frame;

my $server = "$FindBin::Bin/scrcpy/scrcpy-server";
die "The bundled Android text helper is missing.\n" unless -f $server;
open my $random, '<:raw', '/dev/urandom' or die "Could not create a session.\n";
read($random, my $bytes, 4) == 4 or die "Could not create a session.\n";
close $random;
my $id = sprintf('%08x', unpack('N', $bytes) & 0x7fffffff);
my $jar = "/data/local/tmp/adb-text-$id.jar";
my ($port, $server_pid, $staged, $socket);

# All adb commands are bound to the original device even if selection changes.
sub adb_command {
    my ($seconds, @args) = @_;
    my $pid = open(my $out, '-|');
    die "Could not start Android Debug Bridge.\n" unless defined $pid;
    if (!$pid) {
        open STDERR, '>&', STDOUT or exit 1;
        open STDIN, '<', '/dev/null' or exit 1;
        exec {$adb} $adb, @target, @args or exit 1;
    }
    my $result = '';
    my $ok = eval {
        local $SIG{ALRM} = sub { die "Android Debug Bridge timed out.\n" };
        alarm $seconds;
        { local $/; $result = <$out> // ''; }
        my $success = close $out;
        alarm 0;
        die "Android Debug Bridge rejected the command. Check the device connection and USB debugging authorization.\n"
            unless $success;
        1;
    };
    my $error = $@;
    alarm 0;
    if (!$ok) {
        if (defined fileno $out) { kill 'KILL', $pid; close $out; }
        die $error;
    }
    return $result;
}

sub read_exact {
    my ($n) = @_;
    my $data = '';
    while (length($data) < $n) {
        my $got = sysread($socket, $data, $n - length($data), length($data));
        die "Android closed the text connection.\n" unless defined $got && $got > 0;
    }
    return $data;
}

sub write_message {
    my ($msg) = @_;
    my $offset = 0;
    while ($offset < length $msg) {
        my $sent = syswrite($socket, $msg, length($msg) - $offset, $offset);
        die "Could not send text to Android.\n" unless defined $sent && $sent > 0;
        $offset += $sent;
    }
}

sub is_clipboard_sensitive {
    my $dump = eval { adb_command(3, 'shell', 'dumpsys', 'clipboard') };
    return 0 unless defined $dump && length($dump);
    return ($dump =~ /(?:IS_SENSITIVE|isSensitive)\s*=\s*true/i) ? 1 : 0;
}

sub read_clipboard {
    local $SIG{ALRM} = sub { die "Android did not return the clipboard.\n" };
    alarm 8;
    write_message(pack('CC', 8, 0));
    die "Unexpected clipboard reply from Android.\n" unless read_exact(1) eq "\0";
    my $size = unpack('N', read_exact(4));
    die "Android clipboard exceeds the 262130-byte limit.\n" if $size > $max_text;
    my $data = $size > 0 ? read_exact($size) : '';
    alarm 0;
    return $data;
}

sub send_inject_text {
    my ($value) = @_;
    validate_text($value);
    local $SIG{ALRM} = sub { die "Android did not accept direct text input.\n" };
    alarm 10;
    # scrcpy SC_CONTROL_MSG_TYPE_INJECT_TEXT (type 1): injects printable ASCII without touching clipboard.
    write_message(pack('CN', 1, length($value)) . $value);
    alarm 0;
}

sub send_clipboard {
    my ($value, $sequence) = @_;
    validate_text($value);
    local $SIG{ALRM} = sub { die "Android did not acknowledge the clipboard. Unlock the device and try again.\n" };
    alarm 15;
    my $token = pack('Q>', $sequence);
    # scrcpy v5.0.1: SET_CLIPBOARD with paste=false, then verify using GET_CLIPBOARD.
    write_message(pack('C', 9) . $token . pack('CN', 0, length($value)) . $value);
    die "Android did not acknowledge the clipboard.\n" unless read_exact(9) eq pack('C', 1) . $token;
    write_message(pack('CC', 8, 0));
    die "Unexpected clipboard reply from Android.\n" unless read_exact(1) eq "\0";
    my $size = unpack('N', read_exact(4));
    die "Android did not retain the supplied text.\n" unless $size == length($value) && read_exact($size) eq $value;
    alarm 0;
}

# The Android clipboard is shared across displays and can also be reached by
# more than one ADB transport. Serialize text helpers through paste completion.
# The helper owns the lock so closing its viewer cannot release it mid-paste.
sub with_clipboard_lock {
    my ($send) = @_;
    my $path = File::Spec->catfile(File::Spec->tmpdir(), 'amirror-text-clipboard.lock');
    sysopen(my $lock, $path, O_CREAT | O_NOFOLLOW | O_RDWR, 0600)
        or die "Could not open the Android clipboard lock.\n";
    fcntl($lock, F_SETFD, FD_CLOEXEC) or die "Could not configure the Android clipboard lock.\n";
    local $SIG{ALRM} = sub { die "Android clipboard is busy. Try again.\n" };
    alarm 30;
    flock($lock, LOCK_EX) or die "Could not lock the Android clipboard.\n";
    alarm 0;
    $send->();
}

sub send_display_key {
    my ($key) = @_;
    # Pin even display zero explicitly. Android's input shell waits for dispatch
    # completion before another helper is allowed to replace the clipboard.
    my $result = adb_command(8, 'shell', 'input', '-d', 0 + $display, 'keyevent', $key);
    die "Android rejected input on the mirrored display.\n" if $result =~ /\S/;
}

$SIG{PIPE} = 'IGNORE';
$SIG{TERM} = $SIG{INT} = sub { die "Text delivery canceled.\n" };
my $ok = eval {
    die "Unlock and authorize this device first.\n" unless adb_command(8, 'get-state') =~ /^device\s*$/;
    $staged = 1;
    adb_command(20, 'push', $server, $jar);
    my $out = adb_command(8, 'forward', 'tcp:0', "localabstract:scrcpy_$id");
    ($port) = $out =~ /^(\d+)\s*$/;
    die "Could not open the Android text connection.\n" unless $port;

    $server_pid = fork();
    die "Could not start the Android text helper.\n" unless defined $server_pid;
    if (!$server_pid) {
        open STDIN, '<', '/dev/null' or exit 1;
        open STDOUT, '>', '/dev/null' or exit 1;
        open STDERR, '>&', STDOUT or exit 1;
        # Only generated hex enters the remote shell. The message stays on the socket.
        my $timeout = $stream ? '' : 'timeout 40 ';
        my $display_option = $stream ? ' display_id=' . (0 + $display) : '';
        my $cmd = "CLASSPATH=$jar ${timeout}app_process / com.genymobile.scrcpy.Server 5.0.1"
            . " scid=$id tunnel_forward=true video=false audio=false control=true"
            . " cleanup=false power_on=false send_device_meta=false clipboard_autosync=false" . $display_option . ";"
            . " rm -f $jar";
        exec {$adb} $adb, @target, 'shell', $cmd or exit 1;
    }
    local $SIG{ALRM} = sub { die "Android did not acknowledge the clipboard. Unlock the device and try again.\n" };
    alarm 15;
    # Forwarding can accept a host connection before the abstract socket is bound.
    while (1) {
        $socket = IO::Socket::INET->new(PeerAddr => '127.0.0.1', PeerPort => $port, Proto => 'tcp', Timeout => 2);
        if ($socket) {
            my $count = sysread($socket, my $marker, 1);
            last if defined $count && $count == 1 && $marker eq "\0";
            close $socket; undef $socket;
        }
        if (waitpid($server_pid, WNOHANG) == $server_pid) {
            undef $server_pid;
            die "The Android text helper could not start on this device.\n";
        }
        sleep 0.08;
    }
    alarm 0;
    if ($stream) {
        my %keys = (delete => 67, forwardDelete => 112, enter => 66, tab => 61,
                    left => 21, right => 22, up => 19, down => 20);
        my $sequence = 1;
        while (defined $frame) {
            my ($kind, $value) = unpack('a a*', $frame);
            if ($kind eq 'A') {
                send_inject_text($value);
            } elsif ($kind eq 'P') {
                with_clipboard_lock(sub {
                    my $sensitive = eval { is_clipboard_sensitive() } || 0;
                    my $previous = $sensitive ? undef : eval { read_clipboard() };
                    send_clipboard($value, $sequence++);
                    send_display_key(279);
                    if (defined $previous && length($previous) && $previous ne $value) {
                        eval { send_clipboard($previous, $sequence++) };
                    }
                });
            } elsif ($kind eq 'T') {
                with_clipboard_lock(sub {
                    send_clipboard($value, $sequence++);
                    send_display_key(279);
                });
            } elsif ($kind eq 'K' && exists $keys{$value}) {
                send_display_key($keys{$value});
            } else {
                die "Unknown viewer input.\n";
            }
            print STDOUT "OK\n" or die "The viewer closed the text stream.\n";
            $frame = read_frame();
        }
    } elsif ($get) {
        with_clipboard_lock(sub {
            my $value = read_clipboard();
            if (length($value)) {
                eval { decode('UTF-8', $value, FB_CROAK | LEAVE_SRC); 1 }
                    or die "Android clipboard text is not valid UTF-8.\n";
            }
            print STDOUT $value or die "Could not return the Android clipboard.\n";
        });
    } else {
        with_clipboard_lock(sub {
            send_clipboard($text, 1);
            if ($paste eq 'paste') {
                eval { adb_command(8, 'shell', 'input', 'keyevent', '279'); 1 }
                    or die "Text was copied, but the paste request failed. Paste on the phone.\n";
            }
        });
    }
    1;
};
my $error = $@;
alarm 0;
close $socket if $socket;
if ($server_pid) {
    my $until = time + 1.5;
    while (waitpid($server_pid, WNOHANG) == 0) {
        if (time >= $until) { kill 'KILL', $server_pid; waitpid($server_pid, 0); last; }
        sleep 0.05;
    }
}
eval { adb_command(4, 'forward', '--remove', "tcp:$port") } if $port;
eval { adb_command(4, 'shell', 'rm', '-f', $jar) } if $staged;
die $error unless $ok;
