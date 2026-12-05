import Foundation

@main
struct StandaloneInputSmoke {
    static func main() async throws {
        let files = FileManager.default
        let fixture = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let resources = fixture.appendingPathComponent("Resources")
        let helper = resources.appendingPathComponent("send-text.pl")
        let executable = fixture.appendingPathComponent("Helpers/scrcpy")
        let received = fixture.appendingPathComponent("received")
        try files.createDirectory(at: resources, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: fixture) }
        // This stub exercises the real subprocess framing without ADB, a device or a GUI.
        try #"""
        use strict;
        use warnings;
        use FindBin;
        die unless join(':', @ARGV[0..3]) eq '/test/adb:serial-1:5039:ime';
        die unless $ARGV[4] =~ /^(?:0|7|12)$/;
        $| = 1;
        open my $out, '>:raw', "$FindBin::Bin/../received" or die;
        $out->autoflush(1);
        while (read(STDIN, my $header, 4) == 4) {
            my $size = unpack('N', $header);
            read(STDIN, my $frame, $size) == $size or die;
            print $out "$frame\n";
            if ($frame eq 'Twait') { sleep 30; }
            print "OK\n";
        }
        """#.write(to: helper, atomically: true, encoding: .utf8)

        let env = [
            "ADB": "/test/adb", "ADB_SERVER_SOCKET": "tcp:127.0.0.1:5039",
            "ADB_MIRROR_SERIAL": "serial-1", "ADB_MIRROR_DISPLAY_ID": "0",
            "ADB_MIRROR_STANDALONE_INPUT": "1",
        ]
        precondition(MirrorInputTarget(environment: env, executable: executable) == nil)
        for record in ["", "0\n", "-3\n", "12", "+12\n", "12\n11\n", "2147483648\n"] {
            precondition(MirrorInputTarget(environment: env, virtualDisplay: Data(record.utf8),
                                           executable: executable) == nil)
        }
        let record = Data("12\n".utf8)
        var badServer = env
        badServer["ADB_SERVER_SOCKET"] = "tcp:localhost:5039"
        precondition(MirrorInputTarget(environment: badServer, virtualDisplay: record, executable: executable) == nil)
        var badSerial = env
        badSerial["ADB_MIRROR_SERIAL"] = ""
        precondition(MirrorInputTarget(environment: badSerial, virtualDisplay: record, executable: executable) == nil)
        var main = env
        main.removeValue(forKey: "ADB_MIRROR_STANDALONE_INPUT")
        precondition(MirrorInputTarget(environment: main, executable: executable)?.arguments.last == "0")
        for invalid in ["", "-1", "2147483648"] {
            main["ADB_MIRROR_DISPLAY_ID"] = invalid
            precondition(MirrorInputTarget(environment: main, executable: executable) == nil)
        }
        main.removeValue(forKey: "ADB_MIRROR_DISPLAY_ID")
        precondition(MirrorInputTarget(environment: main, executable: executable) == nil)
        main["ADB_MIRROR_DISPLAY_ID"] = "7"

        let target = MirrorInputTarget(environment: env, virtualDisplay: record, executable: executable)!
        let (input, output) = AsyncStream<Data>.makeStream()
        for frame in ["T你好", "Kleft", "Kdelete", "Kenter"] { output.yield(Data(frame.utf8)) }
        output.finish()
        try await target.deliver(input)
        let ordered = try String(contentsOf: received, encoding: .utf8)
        precondition(ordered == "T你好\nKleft\nKdelete\nKenter\n")

        let coverTarget = MirrorInputTarget(environment: main, executable: executable)!
        precondition(coverTarget.arguments.last == "7")
        for target in [target, coverTarget] {
            try files.removeItem(at: received)
            let (pending, sender) = AsyncStream<Data>.makeStream()
            sender.yield(Data("Twait".utf8))
            sender.yield(Data("Tdrop".utf8))
            let delivery = Task.detached { try await target.deliver(pending) }
            let clock = ContinuousClock()
            let deadline = clock.now + .seconds(5)
            while (try? String(contentsOf: received, encoding: .utf8)) != "Twait\n" {
                precondition(clock.now < deadline, "Helper never received the first frame.")
                try await Task.sleep(for: .milliseconds(20))
            }
            delivery.cancel()
            sender.finish()
            _ = await delivery.result
            precondition(clock.now < deadline, "Cancellation did not interrupt the in-flight frame.")
            let canceled = try String(contentsOf: received, encoding: .utf8)
            precondition(canceled == "Twait\n")
        }
        print("Full-device and standalone binding, UTF-8 framing, ordered editing keys and cancellation passed.")
    }
}
