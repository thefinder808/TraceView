import XCTest
@testable import TraceViewCore

/// Covers the remote (SSH) stream's decisions that don't need a live
/// server: when to reconnect, when to give up, and the command it runs.
final class RemoteLogStreamTests: XCTestCase {

    // MARK: - Termination

    func testCleanRemoteExitIsNotRetried() {
        // A command that doesn't follow (`docker logs web`) prints and exits
        // 0. Retrying it used to append the same output every second.
        let action = RemoteLogStream.terminationAction(
            status: 0, stderr: "", everConnected: true, attempt: 1)
        guard case .fail(let message) = action else {
            return XCTFail("exit 0 must not reconnect, got \(action)")
        }
        XCTAssertTrue(message.contains("finished"))
    }

    func testRemoteCommandFailureIsNotRetriedAndShowsStderr() {
        let action = RemoteLogStream.terminationAction(
            status: 127, stderr: "bash: jornalctl: command not found\n",
            everConnected: false, attempt: 1)
        XCTAssertEqual(action, .fail(
            "The remote command exited with status 127.\nbash: jornalctl: command not found"))
    }

    func testRemoteFilePermissionErrorIsNotReadAsSSHAuth() {
        // "Permission denied" from the remote command is about the file,
        // not about the ssh key.
        let action = RemoteLogStream.terminationAction(
            status: 1, stderr: "cat: /root/app.log: Permission denied",
            everConnected: false, attempt: 1)
        guard case .fail(let message) = action else { return XCTFail() }
        XCTAssertFalse(message.contains("Authentication failed"))
        XCTAssertTrue(message.contains("/root/app.log"))
    }

    func testDroppedConnectionReconnects() {
        let action = RemoteLogStream.terminationAction(
            status: 255, stderr: "Connection to host closed by remote host.",
            everConnected: true, attempt: 50)
        XCTAssertEqual(action, .reconnect)
    }

    func testSSHAuthFailureIsFatal() {
        let action = RemoteLogStream.terminationAction(
            status: 255, stderr: "user@host: Permission denied (publickey).",
            everConnected: false, attempt: 1)
        guard case .fail(let message) = action else { return XCTFail() }
        XCTAssertTrue(message.contains("Authentication failed"))
    }

    func testNeverConnectedHostGivesUpAfterTheCap() {
        let stderr = "ssh: connect to host 10.255.255.1 port 22: Operation timed out"
        let cap = RemoteLogStream.maxInitialConnectAttempts
        XCTAssertEqual(RemoteLogStream.terminationAction(
            status: 255, stderr: stderr, everConnected: false, attempt: cap), .reconnect)
        XCTAssertEqual(RemoteLogStream.terminationAction(
            status: 255, stderr: stderr, everConnected: false, attempt: cap + 1), .fail(stderr))
    }

    func testQuietSessionIsNotCalledConnectedBeforeSSHTimesOut() {
        // An unreachable host keeps ssh running until ConnectTimeout. The
        // grace must outlast it, or the dead host is marked connected and
        // the attempt cap above never applies.
        XCTAssertGreaterThan(RemoteLogStream.connectedGrace,
                             TimeInterval(RemoteLogStream.connectTimeoutSeconds))
        let args = RemoteLogStream.sshArguments(for: SSHConfig(target: "h", remotePath: "/x"))
        XCTAssertTrue(args.contains("ConnectTimeout=\(RemoteLogStream.connectTimeoutSeconds)"))
    }

    // MARK: - Target guard

    func testTargetIsAfterDoubleDashSoItCantBeAnOption() {
        let args = RemoteLogStream.sshArguments(
            for: SSHConfig(target: "-oProxyCommand=open -a Calculator", remotePath: "/x"))
        let dashes = args.firstIndex(of: "--")
        XCTAssertNotNil(dashes)
        XCTAssertEqual(args[dashes! + 1], "-oProxyCommand=open -a Calculator")
        // No option sits after "--" except the target and the command.
        XCTAssertEqual(args.count, dashes! + 3)
    }

    func testDashLeadingTargetIsRefusedInTheSheet() {
        XCTAssertNotNil(SSHConfig.targetError("-oProxyCommand=x"))
        XCTAssertNil(SSHConfig.targetError("deploy@example.com"))
        XCTAssertNil(SSHConfig.targetError("my-alias"))
    }

    func testInvalidHostNameIsFatal() {
        let action = RemoteLogStream.terminationAction(
            status: 255, stderr: "hostname contains invalid characters",
            everConnected: false, attempt: 1)
        guard case .fail(let message) = action else { return XCTFail() }
        XCTAssertTrue(message.contains("Invalid host name"))
    }

    // MARK: - Remote command

    func testTildePathExpandsOnTheRemoteSide() {
        let cfg = SSHConfig(target: "h", remotePath: "~/app/server log.txt", initialLines: 5)
        XCTAssertEqual(cfg.effectiveRemoteCommand(), #"tail -n 5 -F "$HOME"/'app/server log.txt'"#)
    }

    func testBareTildeAndAbsolutePaths() {
        XCTAssertEqual(SSHConfig.remotePathArgument("~"), #""$HOME""#)
        XCTAssertEqual(SSHConfig.remotePathArgument("/var/log/it's.log"), #"'/var/log/it'\''s.log'"#)
        // Only a leading ~/ is special.
        XCTAssertEqual(SSHConfig.remotePathArgument("/tmp/~/x"), "'/tmp/~/x'")
    }

    func testFollowOnlySkipsBacklog() {
        let cfg = SSHConfig(target: "h", remotePath: "/x", initialLines: 500)
        XCTAssertEqual(cfg.effectiveRemoteCommand(followOnly: true), "tail -n 0 -F '/x'")
    }

    func testLastLinesKeepsTheNewestNonBlankLines() {
        XCTAssertEqual(RemoteLogStream.lastLines(of: "a\n\nb\n  c  \nd\n", count: 3), "b\nc\nd")
        XCTAssertEqual(RemoteLogStream.lastLines(of: "\n \n", count: 3), "")
    }
}
