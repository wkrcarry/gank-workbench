import Virtualization

final class ClipboardSharing {
    private var preparedAttachment: VZSpiceAgentPortAttachment?

    func configure(_ configuration: VZVirtualMachineConfiguration) {
        let console = VZVirtioConsoleDeviceConfiguration()
        let port = VZVirtioConsolePortConfiguration()
        port.name = VZSpiceAgentPortAttachment.spiceAgentPortName
        // VZ prepares the SPICE connection as part of starting the VM. A newly
        // allocated attachment cannot be substituted into a running console.
        port.attachment = VZSpiceAgentPortAttachment()
        console.ports[0] = port
        configuration.consoleDevices.append(console)
    }

    func setActive(_ active: Bool, on vm: VZVirtualMachine) {
        for case let console as VZVirtioConsoleDevice in vm.consoleDevices {
            guard let port = console.ports[0], port.name == VZSpiceAgentPortAttachment.spiceAgentPortName else { continue }
            if preparedAttachment == nil {
                preparedAttachment = port.attachment as? VZSpiceAgentPortAttachment
            }
            if active && port.attachment == nil {
                port.attachment = preparedAttachment
            } else if !active && port.attachment != nil {
                port.attachment = nil
            }
            return
        }
    }
}
