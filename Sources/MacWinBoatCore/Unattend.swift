import Foundation

/// Generates `autounattend.xml` for a hands-off Windows 11 install.
///
/// What it does:
/// - Wipes disk 0 and installs Windows 11 Pro or IoT Enterprise LTSC (Home can't host RDP).
/// - Skips the TPM / Secure Boot / RAM checks in setup (QEMU's stock UEFI has
///   no Secure Boot) and stops automatic BitLocker device encryption.
/// - Creates one local administrator, skips every OOBE screen and logs in once.
/// - At that first logon: installs the virtio drivers found on the answer ISO,
///   turns on RDP and RemoteApp for any program, then shuts down. The shutdown
///   is how the host knows the install finished.
public struct Unattend: Sendable {
    /// Which Windows to install from the disc, and the key setup gets.
    public struct Edition: Sendable, Equatable {
        /// How setup finds the image: by name, or by its number on the disc.
        var imageSelector: (key: String, value: String) { index.map { ("/IMAGE/INDEX", String($0)) } ?? ("/IMAGE/NAME", name) }
        public var name: String
        /// The image's number in install.wim; nil picks it by name.
        public var index: Int?
        /// The user's own key, or a generic one that only picks the edition
        /// and does not activate Windows. Nil for evaluation discs.
        public var productKey: String?

        public init(name: String, index: Int? = nil, productKey: String? = nil) {
            self.name = name
            self.index = index
            self.productKey = productKey
        }

        /// Windows 11 Pro from Microsoft's multi-edition consumer disc.
        public static let pro = Edition(name: "Windows 11 Pro", productKey: "VK7JG-NPHTM-C97JM-9MPGT-3V66T")
        /// An evaluation disc's only image, which needs no key.
        public static let ltscEval = Edition(name: "Evaluation", index: 1)

        public static func == (a: Edition, b: Edition) -> Bool {
            a.name == b.name && a.index == b.index && a.productKey == b.productKey
        }
    }

    public var username: String
    public var password: String
    public var computerName: String
    public var locale: String
    public var timeZone: String
    public var edition: Edition
    public var platform: Platform

    public init(
        username: String,
        password: String,
        computerName: String = "MACWINBOAT",
        locale: String = "en-US",
        timeZone: String = "UTC",
        edition: Edition = .pro,
        platform: Platform = .host
    ) {
        self.platform = platform
        self.username = username
        self.password = password
        self.computerName = computerName
        self.locale = locale
        self.timeZone = timeZone
        self.edition = edition
    }

    /// Folder on the answer ISO that holds driver `.inf` files.
    public static let driverFolder = "drivers"
    /// Marker file used to find the answer ISO's drive letter from inside Windows.
    public static let markerFile = "macwinboat.tag"

    /// Commands run once, at the first logon, in order.
    var firstLogonCommands: [String] {
        let tsKey = #"HKLM\SYSTEM\CurrentControlSet\Control\Terminal Server"#
        let allowList = #"HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Terminal Server\TSAppAllowList"#
        return [
            // Find the answer ISO by its marker file and install every driver on it.
            #"cmd /c for %d in (D E F G H I J K) do if exist %d:\\#(Self.markerFile) pnputil /add-driver %d:\\#(Self.driverFolder)\*.inf /subdirs /install"#,
            #"reg add "\#(tsKey)" /v fDenyTSConnections /t REG_DWORD /d 0 /f"#,
            #"netsh advfirewall firewall set rule group="remote desktop" new enable=Yes"#,
            // Allow any program to run as a RemoteApp, not just an allow-list.
            #"reg add "\#(allowList)" /v fDisabledAllowList /t REG_DWORD /d 1 /f"#,
            #"reg add "HKLM\SOFTWARE\Policies\Microsoft\Windows NT\Terminal Services" /v fAllowUnlistedRemotePrograms /t REG_DWORD /d 1 /f"#,
            "net accounts /maxpwage:unlimited",
            // UAC prompts on the normal desktop, so they show up as a window
            // on the Mac. On the secure desktop, which a RemoteApp session
            // can't show, they hid or broke the app windows.
            #"reg add "HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System" /v PromptOnSecureDesktop /t REG_DWORD /d 0 /f"#,
            // AutoLogon is only for this first logon. Left on, every boot logs
            // in at the console and each RemoteApp connection has to evict it.
            #"reg add "HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon" /v AutoAdminLogon /t REG_SZ /d 0 /f"#,
            #"reg delete "HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon" /v DefaultPassword /f"#,
            #"powercfg /change standby-timeout-ac 0"#,
            #"powercfg /hibernate off"#,
            // Signals the host that setup is done.
            #"shutdown /s /t 15 /c "macWinBoat setup finished""#,
        ]
    }

    var windowsPECommands: [String] {
        let lab = #"HKLM\SYSTEM\Setup\LabConfig"#
        return ["BypassTPMCheck", "BypassSecureBootCheck", "BypassRAMCheck", "BypassCPUCheck"].map {
            #"reg add \#(lab) /v \#($0) /t REG_DWORD /d 1 /f"#
        }
    }

    var specializeCommands: [String] {
        [
            #"reg add HKLM\SYSTEM\CurrentControlSet\Control\BitLocker /v PreventDeviceEncryption /t REG_DWORD /d 1 /f"#,
            #"reg add HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\OOBE /v BypassNRO /t REG_DWORD /d 1 /f"#,
        ]
    }

    public var xml: String {
        let arch = #"processorArchitecture="\#(platform.unattendArchitecture)" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS" xmlns:wcm="http://schemas.microsoft.com/WMIConfig/2002/State" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance""#

        func commands(_ list: [String], tag: String, element: String, extra: (Int) -> String = { _ in "" }) -> String {
            list.enumerated().map { i, cmd in
                """
                        <\(element) wcm:action="add">
                          <Order>\(i + 1)</Order>
                          <\(tag)>\(escape(cmd))</\(tag)>\(extra(i))
                        </\(element)>
                """
            }.joined(separator: "\n")
        }

        let u = escape(username), p = escape(password), loc = escape(locale)
        let productKeyXML = edition.productKey.map {
            "<ProductKey><Key>\(escape($0))</Key><WillShowUI>OnError</WillShowUI></ProductKey>"
        } ?? "<!-- no product key: evaluation disc -->"

        return """
        <?xml version="1.0" encoding="utf-8"?>
        <unattend xmlns="urn:schemas-microsoft-com:unattend">
          <settings pass="windowsPE">
            <component name="Microsoft-Windows-International-Core-WinPE" \(arch)>
              <SetupUILanguage><UILanguage>\(loc)</UILanguage></SetupUILanguage>
              <InputLocale>\(loc)</InputLocale>
              <SystemLocale>\(loc)</SystemLocale>
              <UILanguage>\(loc)</UILanguage>
              <UserLocale>\(loc)</UserLocale>
            </component>
            <component name="Microsoft-Windows-Setup" \(arch)>
              <RunSynchronous>
        \(commands(windowsPECommands, tag: "Path", element: "RunSynchronousCommand"))
              </RunSynchronous>
              <DiskConfiguration>
                <Disk wcm:action="add">
                  <DiskID>0</DiskID>
                  <WillWipeDisk>true</WillWipeDisk>
                  <CreatePartitions>
                    <CreatePartition wcm:action="add"><Order>1</Order><Type>EFI</Type><Size>300</Size></CreatePartition>
                    <CreatePartition wcm:action="add"><Order>2</Order><Type>MSR</Type><Size>16</Size></CreatePartition>
                    <CreatePartition wcm:action="add"><Order>3</Order><Type>Primary</Type><Extend>true</Extend></CreatePartition>
                  </CreatePartitions>
                  <ModifyPartitions>
                    <ModifyPartition wcm:action="add"><Order>1</Order><PartitionID>1</PartitionID><Format>FAT32</Format><Label>System</Label></ModifyPartition>
                    <ModifyPartition wcm:action="add"><Order>2</Order><PartitionID>2</PartitionID></ModifyPartition>
                    <ModifyPartition wcm:action="add"><Order>3</Order><PartitionID>3</PartitionID><Format>NTFS</Format><Label>Windows</Label><Letter>C</Letter></ModifyPartition>
                  </ModifyPartitions>
                </Disk>
              </DiskConfiguration>
              <ImageInstall>
                <OSImage>
                  <InstallFrom>
                    <MetaData wcm:action="add"><Key>\(edition.imageSelector.key)</Key><Value>\(escape(edition.imageSelector.value))</Value></MetaData>
                  </InstallFrom>
                  <InstallTo><DiskID>0</DiskID><PartitionID>3</PartitionID></InstallTo>
                </OSImage>
              </ImageInstall>
              <UserData>
                <AcceptEula>true</AcceptEula>
                \(productKeyXML)
              </UserData>
            </component>
          </settings>
          <settings pass="specialize">
            <component name="Microsoft-Windows-Shell-Setup" \(arch)>
              <ComputerName>\(escape(computerName))</ComputerName>
              <TimeZone>\(escape(timeZone))</TimeZone>
            </component>
            <component name="Microsoft-Windows-Deployment" \(arch)>
              <RunSynchronous>
        \(commands(specializeCommands, tag: "Path", element: "RunSynchronousCommand"))
              </RunSynchronous>
            </component>
          </settings>
          <settings pass="oobeSystem">
            <component name="Microsoft-Windows-International-Core" \(arch)>
              <InputLocale>\(loc)</InputLocale>
              <SystemLocale>\(loc)</SystemLocale>
              <UILanguage>\(loc)</UILanguage>
              <UserLocale>\(loc)</UserLocale>
            </component>
            <component name="Microsoft-Windows-Shell-Setup" \(arch)>
              <OOBE>
                <HideEULAPage>true</HideEULAPage>
                <HideLocalAccountScreen>true</HideLocalAccountScreen>
                <HideOEMRegistrationScreen>true</HideOEMRegistrationScreen>
                <HideOnlineAccountScreens>true</HideOnlineAccountScreens>
                <HideWirelessSetupInOOBE>true</HideWirelessSetupInOOBE>
                <ProtectYourPC>3</ProtectYourPC>
              </OOBE>
              <UserAccounts>
                <LocalAccounts>
                  <LocalAccount wcm:action="add">
                    <Name>\(u)</Name>
                    <Group>Administrators</Group>
                    <Password><Value>\(p)</Value><PlainText>true</PlainText></Password>
                  </LocalAccount>
                </LocalAccounts>
              </UserAccounts>
              <AutoLogon>
                <Enabled>true</Enabled>
                <LogonCount>1</LogonCount>
                <Username>\(u)</Username>
                <Password><Value>\(p)</Value><PlainText>true</PlainText></Password>
              </AutoLogon>
              <FirstLogonCommands>
        \(commands(firstLogonCommands, tag: "CommandLine", element: "SynchronousCommand", extra: { _ in "\n          <RequiresUserInput>false</RequiresUserInput>" }))
              </FirstLogonCommands>
            </component>
          </settings>
        </unattend>

        """
    }
}

func escape(_ s: String) -> String {
    s.replacingOccurrences(of: "&", with: "&amp;")
        .replacingOccurrences(of: "<", with: "&lt;")
        .replacingOccurrences(of: ">", with: "&gt;")
        .replacingOccurrences(of: "\"", with: "&quot;")
}

/// A random password made of letters and digits, safe in XML and cmd.exe.
public func randomPassword(length: Int = 24) -> String {
    let chars = Array("ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789")
    var rng = SystemRandomNumberGenerator()
    // Always include each class so Windows complexity rules are met.
    var out = [chars[Int.random(in: 0..<24, using: &rng)],
               chars[Int.random(in: 24..<49, using: &rng)],
               chars[Int.random(in: 49..<chars.count, using: &rng)]]
    while out.count < length { out.append(chars.randomElement(using: &rng)!) }
    return String(out.shuffled(using: &rng))
}
