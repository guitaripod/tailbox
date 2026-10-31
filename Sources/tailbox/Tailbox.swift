import ArgumentParser
import TailboxCore

@main
struct TailboxCLI: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "tailbox",
        abstract: "Reach the files on your other machines over Tailscale.",
        discussion: "Remote paths are written peer:path (home root) or peer~root:path.",
        version: TailboxVersion.current,
        subcommands: [
            List.self, Stat.self, Get.self, Put.self, Cat.self, MakeDirectory.self, Remove.self, Move.self, Hash.self,
            Join.self, Peers.self, Forget.self, Watch.self, Doctor.self,
            Invite.self, Status.self, Confirm.self, Rescan.self, Revoke.self,
        ]
    )
}
