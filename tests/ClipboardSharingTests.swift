import Foundation
import Virtualization

// Build with Host/ClipboardSharing.swift and sign with Host/VMRunner.entitlements.
// An optional argument selects a built DesktopLinux resource directory.
@main
struct ClipboardSharingTests {
    @MainActor static func main() async throws {
        let assets = URL(fileURLWithPath: CommandLine.arguments.dropFirst().first
            ?? "dist/Gank 工作台.app/Contents/Resources/DesktopLinux", isDirectory: true)
        let boot = VZLinuxBootLoader(kernelURL: assets.appendingPathComponent("vmlinuz"))
        boot.initialRamdiskURL = assets.appendingPathComponent("initramfs")
        boot.commandLine = "rdinit=/bin/sh panic=-1"
        let config = VZVirtualMachineConfiguration()
        config.bootLoader = boot
        config.cpuCount = VZVirtualMachineConfiguration.minimumAllowedCPUCount
        config.memorySize = max(VZVirtualMachineConfiguration.minimumAllowedMemorySize, 512 << 20)

        let sharing = ClipboardSharing()
        sharing.configure(config)
        guard let consoleConfig = config.consoleDevices.first as? VZVirtioConsoleDeviceConfiguration,
              let configured = consoleConfig.ports[0]?.attachment as? VZSpiceAgentPortAttachment else {
            fatalError("SPICE attachment must be prepared in the VM configuration")
        }
        // Exercise the real Apple attachment without exposing the system pasteboard.
        configured.sharesClipboard = false
        try config.validate()
        let vm = VZVirtualMachine(configuration: config)
        try await vm.start()
        guard let device = vm.consoleDevices.first as? VZVirtioConsoleDevice,
              let port = device.ports[0],
              let original = port.attachment as? VZSpiceAgentPortAttachment else {
            fatalError("Missing runtime SPICE port")
        }
        precondition(!original.sharesClipboard)
        // App and window notifications can report the same focus transition twice.
        for focused in [false, false, true, true, false, true, false] {
            sharing.setActive(focused, on: vm)
            precondition(focused ? port.attachment === original : port.attachment == nil)
        }
        try await vm.stop()
        print("PASS: focus changes reused the same prepared SPICE attachment")
    }
}
