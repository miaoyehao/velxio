import Cocoa
import WebKit
import CFNetwork

final class AppDelegate: NSObject, NSApplicationDelegate, WKNavigationDelegate {
    var window: NSWindow!
    var webView: WKWebView!
    var serverProcess: Process?
    var port: Int = 8137
    var resources: URL { Bundle.main.resourceURL! }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        buildMenu()

        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .default()
        cfg.preferences.setValue(true, forKey: "developerExtrasEnabled")

        webView = WKWebView(frame: .zero, configuration: cfg)
        webView.navigationDelegate = self
        webView.setValue(false, forKey: "drawsBackground")

        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1360, height: 900),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Velxio"
        window.minSize = NSSize(width: 980, height: 640)
        window.backgroundColor = NSColor(calibratedWhite: 0.05, alpha: 1)
        window.contentView = webView
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)

        showLoading("Starting Velxio…")
        port = findFreePort(start: 8137)
        startServer()
        poll(120)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationWillTerminate(_ notification: Notification) {
        if serverProcess?.isRunning == true { serverProcess?.terminate() }
    }

    // MARK: - Port

    func findFreePort(start: Int) -> Int {
        for p in start...(start + 40) {
            let fd = socket(AF_INET, SOCK_STREAM, 0)
            if fd < 0 { continue }
            var addr = sockaddr_in()
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = in_port_t(UInt16(p).bigEndian)
            addr.sin_addr.s_addr = inet_addr("127.0.0.1")
            var yes: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
            let rc = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            close(fd)
            if rc == 0 { return p }
        }
        return start
    }

    // MARK: - Server

    // MARK: - Writable support dirs

    func supportPath(_ sub: String) -> String {
        NSHomeDirectory() + "/Library/Application Support/Velxio/" + sub
    }

    /// Point `link` at `bundle`, repairing a symlink whose target vanished
    /// (the app moved, e.g. DMG → /Applications). `fileExists` follows links
    /// and reports false for a dangling one, so it cannot be used here.
    func relink(_ link: String, to bundle: String) {
        let fm = FileManager.default
        if let current = try? fm.destinationOfSymbolicLink(atPath: link) {
            if current == bundle { return }
            try? fm.removeItem(atPath: link)
            try? fm.createSymbolicLink(atPath: link, withDestinationPath: bundle)
            return
        }
        if fm.fileExists(atPath: link) { return }   // a real file/dir: keep it
        try? fm.createSymbolicLink(atPath: link, withDestinationPath: bundle)
    }

    /// Copy a mutable file only when it is missing; write through a temp name
    /// so an interrupted first launch cannot leave a truncated index behind.
    func copyIfMissing(_ src: String, _ dst: String) {
        let fm = FileManager.default
        guard !fm.fileExists(atPath: dst) else { return }
        replaceWithCopy(src, dst)
    }

    /// Refresh a bundled index whose copy is stale (app upgrade), without
    /// touching editable config files.
    func copyIfChanged(_ src: String, _ dst: String) {
        let fm = FileManager.default
        if let a = try? fm.attributesOfItem(atPath: src),
           let b = try? fm.attributesOfItem(atPath: dst),
           (a[.size] as? NSNumber)?.int64Value == (b[.size] as? NSNumber)?.int64Value {
            return
        }
        replaceWithCopy(src, dst)
    }

    func replaceWithCopy(_ src: String, _ dst: String) {
        let fm = FileManager.default
        let tmp = dst + ".velxio-tmp"
        try? fm.removeItem(atPath: tmp)
        do {
            try fm.copyItem(atPath: src, toPath: tmp)
            try? fm.removeItem(atPath: dst)
            try fm.moveItem(atPath: tmp, toPath: dst)
        } catch {
            try? fm.removeItem(atPath: tmp)
            NSLog("Velxio: could not seed %@: %@", dst, error.localizedDescription)
        }
    }

    /// First-run seed for ESP-IDF's component manager: the registry cache the
    /// full build ships so the first ESP32 compile does not re-download ~170 MB
    /// of managed components. Never overwrites a cache the user already has.
    /// Runs off the main thread: it is only needed once a build starts.
    func seedEspComponentCache() {
        let src = resources.appendingPathComponent("esp-component-cache").path
        let dest = NSHomeDirectory() + "/Library/Caches/Espressif/ComponentManager"
        guard FileManager.default.fileExists(atPath: src),
              !FileManager.default.fileExists(atPath: dest) else { return }
        let tmp = dest + ".velxio-seeding-" + UUID().uuidString
        DispatchQueue.global(qos: .utility).async {
            let fm = FileManager.default
            try? fm.createDirectory(
                atPath: NSHomeDirectory() + "/Library/Caches/Espressif",
                withIntermediateDirectories: true)
            do {
                try fm.copyItem(atPath: src, toPath: tmp)
                // A build may have already created the real cache meanwhile.
                if fm.fileExists(atPath: dest) {
                    try? fm.removeItem(atPath: tmp)
                } else {
                    try fm.moveItem(atPath: tmp, toPath: dest)
                }
            } catch {
                try? fm.removeItem(atPath: tmp)
                NSLog("Velxio: could not seed the ESP component cache: %@", error.localizedDescription)
            }
        }
    }

    /// Writable arduino-cli data dir seeded from the bundle.
    ///
    /// arduino-cli always rewrites `inventory.yaml` in its data dir, so the
    /// read-only bundle can't be used directly (core list / compile fail with
    /// "read-only file system"). Each bundled vendor package tree is symlinked
    /// into the support dir; a core installed later gets a real directory
    /// beside those links instead of writing into the signed bundle.
    func arduinoDataDir() -> String? {
        let fm = FileManager.default
        let bundled = resources.appendingPathComponent("arduino15").path
        guard fm.fileExists(atPath: bundled) else { return nil }

        let support = supportPath("arduino15")
        // Migrate the older layout, which linked the whole packages/ tree:
        // a dangling parent link makes createDirectory fail, and a live one
        // would send on-demand installs into the app.
        if (try? fm.destinationOfSymbolicLink(atPath: support + "/packages")) != nil {
            try? fm.removeItem(atPath: support + "/packages")
        }
        do {
            try fm.createDirectory(atPath: support + "/packages", withIntermediateDirectories: true)
            try fm.createDirectory(atPath: support + "/staging", withIntermediateDirectories: true)
            try fm.createDirectory(atPath: support + "/tmp", withIntermediateDirectories: true)
        } catch {
            NSLog("Velxio: cannot create the arduino data dir: %@", error.localizedDescription)
            return nil
        }

        let entries = (try? fm.contentsOfDirectory(atPath: bundled)) ?? []
        for name in entries {
            let dest = support + "/" + name
            let target = bundled + "/" + name

            if name == "packages" {
                // One link per vendor, so on-demand `core install` writes a
                // new vendor directory here (writable) instead of into the app.
                let vendors = (try? fm.contentsOfDirectory(atPath: target)) ?? []
                for vendor in vendors {
                    relink(support + "/packages/" + vendor, to: target + "/" + vendor)
                }
                continue
            }

            if name.hasSuffix(".json") || name.hasSuffix(".sig") {
                copyIfChanged(target, dest)      // refresh on app upgrade
                continue
            }
            if name == "arduino-cli.yaml" || name == "inventory.yaml" {
                copyIfMissing(target, dest)      // editable, keep user changes
                continue
            }
            relink(dest, to: target)             // read-only package index etc.
        }
        return support
    }

    /// Writable IDF tools root. `tools/` and `python_env/` stay in the bundle;
    /// `root_managed_components/` must be writable because the component
    /// manager rewrites its dependencies.lock (the target changes per board).
    func espressifToolsDir() -> String? {
        let fm = FileManager.default
        let bundled = resources.appendingPathComponent("espressif").path
        guard fm.fileExists(atPath: bundled) else { return nil }
        let support = supportPath("espressif")
        do {
            try fm.createDirectory(atPath: support, withIntermediateDirectories: true)
        } catch {
            NSLog("Velxio: cannot create the ESP tools dir: %@", error.localizedDescription)
            return nil
        }
        for name in (try? fm.contentsOfDirectory(atPath: bundled)) ?? [] {
            let dest = support + "/" + name
            if name == "tools" || name == "python_env" {
                relink(dest, to: bundled + "/" + name)
            } else {
                copyIfMissing(bundled + "/" + name, dest)
            }
        }
        return support
    }


    /// A local HTTP proxy to use for core/toolchain downloads, if one is
    /// configured or running: `VELXIO_HTTP_PROXY`, the macOS system proxy,
    /// or a common local proxy port (Loon/Clash/Surge). Downloading an
    /// Arduino core from China without one is ~400 KB/s.
    func localProxyURL() -> String? {
        let env = ProcessInfo.processInfo.environment
        if let p = env["VELXIO_HTTP_PROXY"], !p.isEmpty { return p }
        if let settings = CFNetworkCopySystemProxySettings()?.takeRetainedValue()
            as? [String: Any] {
            let httpsOn = settings[kCFNetworkProxiesHTTPSEnable as String] as? Int ?? 0
            let httpOn = settings[kCFNetworkProxiesHTTPEnable as String] as? Int ?? 0
            if httpsOn == 1,
               let host = settings[kCFNetworkProxiesHTTPSProxy as String] as? String,
               let port = settings[kCFNetworkProxiesHTTPSPort as String] as? Int {
                return "http://\(host):\(port)"
            }
            if httpOn == 1,
               let host = settings[kCFNetworkProxiesHTTPProxy as String] as? String,
               let port = settings[kCFNetworkProxiesHTTPPort as String] as? Int {
                return "http://\(host):\(port)"
            }
        }
        for p in [7890, 7891, 6152, 1087, 8888, 1080, 8118] where portOpen(p) {
            return "http://127.0.0.1:\(p)"
        }
        return nil
    }

    func portOpen(_ port: Int) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(UInt16(port).bigEndian)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let rc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        return rc == 0
    }

    func startServer() {
        let py = resources.appendingPathComponent("python/bin/python3.12")
        let backend = resources.appendingPathComponent("backend")
        let libs = resources.appendingPathComponent("lib")
        let bin = resources.appendingPathComponent("bin")

        guard FileManager.default.isExecutableFile(atPath: py.path) else {
            showError("Bundle is incomplete: \(py.path) is missing.")
            return
        }

        let p = Process()
        p.executableURL = py
        p.arguments = ["-m", "uvicorn", "app.main:app", "--host", "127.0.0.1", "--port", "\(port)"]
        p.currentDirectoryURL = backend

        seedEspComponentCache()

        var env = ProcessInfo.processInfo.environment
        env["VELXIO_STATIC_DIR"] = resources.appendingPathComponent("web").path
        env["VELXIO_SKIP_CORE_INDEX"] = "1"
        env["DYLD_LIBRARY_PATH"] = libs.path
        env["DYLD_FALLBACK_LIBRARY_PATH"] = libs.path
        env["PATH"] = "\(bin.path):/usr/bin:/bin:/usr/sbin:/sbin"
        env["HOME"] = NSHomeDirectory()
        env["PYTHONUNBUFFERED"] = "1"
        env["PYTHONDONTWRITEBYTECODE"] = "1"

        // Core/toolchain downloads go through the user's proxy when one is
        // available; the API stays local.
        if let proxy = localProxyURL() {
            env["HTTP_PROXY"] = proxy
            env["HTTPS_PROXY"] = proxy
            env["ALL_PROXY"] = proxy
            env["NO_PROXY"] = "127.0.0.1,localhost,::1"
            env["no_proxy"] = "127.0.0.1,localhost,::1"
        }

        // Full build: Arduino cores/toolchains ship inside the bundle, so
        // arduino-cli must read its data dir from the seeded writable copy
        // instead of ~/Library/Arduino15 (which may not exist on another Mac).
        if let dataDir = arduinoDataDir() {
            env["ARDUINO_DIRECTORIES_DATA"] = dataDir
        }

        // ESP32: ESP-IDF + its toolchains/core ship inside the bundle for the
        // full build. The backend compiles through cmake/ninja directly.
        let espIdf = resources.appendingPathComponent("esp-idf")
        if FileManager.default.fileExists(atPath: espIdf.path) {
            env["IDF_PATH"] = espIdf.path
            env["IDF5_PATH"] = espIdf.path
            env["IDF_TOOLS_PATH"] = espressifToolsDir()
                ?? resources.appendingPathComponent("espressif").path
            let core3 = resources.appendingPathComponent("arduino-esp32-3")
            if FileManager.default.fileExists(atPath: core3.path) {
                env["ARDUINO_ESP32_5_PATH"] = core3.path
            }
            // ROM ELFs for gen_gdbinit.py (otherwise every configure warns).
            let romRoot = resources.appendingPathComponent("espressif/tools/esp-rom-elfs")
            if let v = (try? FileManager.default.contentsOfDirectory(atPath: romRoot.path))?.sorted().last {
                env["ESP_ROM_ELF_DIR"] = romRoot.appendingPathComponent(v).path
            }

            // The ESP-IDF build root defaults to /var/lib/velxio-build (the
            // Docker image). A normal Mac user cannot write there.
            let cache = NSHomeDirectory() + "/Library/Caches/Velxio"
            try? FileManager.default.createDirectory(atPath: cache, withIntermediateDirectories: true)
            env["VELXIO_BUILD_ROOT"] = cache + "/build"
            env["VELXIO_ARTIFACT_CACHE"] = cache + "/artifacts"
        } else {
            // Lean build: ESP-IDF can be installed on first use into
            // Application Support; read its paths back on every launch.
            let cfgPath = NSHomeDirectory() + "/Library/Application Support/Velxio/esp/config.json"
            if let data = FileManager.default.contents(atPath: cfgPath),
               let cfg = (try? JSONSerialization.jsonObject(with: data)) as? [String: String] {
                if let idf = cfg["idf"], FileManager.default.fileExists(atPath: idf) {
                    env["IDF_PATH"] = idf
                    env["IDF5_PATH"] = idf
                    if let tools = cfg["tools"], FileManager.default.fileExists(atPath: tools) {
                        env["IDF_TOOLS_PATH"] = tools
                        let rom = tools + "/tools/esp-rom-elfs"
                        if let v = (try? FileManager.default.contentsOfDirectory(atPath: rom))?.sorted().last {
                            env["ESP_ROM_ELF_DIR"] = rom + "/" + v
                        }
                    }
                    if let core = cfg["arduino"], FileManager.default.fileExists(atPath: core) {
                        env["ARDUINO_ESP32_5_PATH"] = core
                    }
                }
            }
            env["VELXIO_AUTO_ESP_INSTALL"] = "1"
            let cache = NSHomeDirectory() + "/Library/Caches/Velxio"
            try? FileManager.default.createDirectory(atPath: cache, withIntermediateDirectories: true)
            env["VELXIO_BUILD_ROOT"] = cache + "/build"
            env["VELXIO_ARTIFACT_CACHE"] = cache + "/artifacts"
        }
        p.environment = env

        let logDir = NSHomeDirectory() + "/Library/Logs/Velxio"
        try? FileManager.default.createDirectory(atPath: logDir, withIntermediateDirectories: true)
        let logPath = logDir + "/server.log"
        FileManager.default.createFile(atPath: logPath, contents: nil)
        if let fh = FileHandle(forWritingAtPath: logPath) {
            p.standardOutput = fh
            p.standardError = fh
        }

        do {
            try p.run()
            serverProcess = p
        } catch {
            showError("Could not launch the bundled Python server:\n\(error.localizedDescription)")
        }
    }

    func healthURL() -> URL { URL(string: "http://127.0.0.1:\(port)/health")! }

    func poll(_ tries: Int) {
        var req = URLRequest(url: healthURL())
        req.timeoutInterval = 2
        req.cachePolicy = .reloadIgnoringLocalCacheData
        URLSession.shared.dataTask(with: req) { _, resp, _ in
            let ok = (resp as? HTTPURLResponse)?.statusCode == 200
            DispatchQueue.main.async {
                if ok {
                    self.loadEditor()
                } else if tries > 0 {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { self.poll(tries - 1) }
                } else {
                    self.showError("The bundled server did not start.\n\nLog: ~/Library/Logs/Velxio/server.log")
                }
            }
        }.resume()
    }

    func loadEditor() {
        window.title = "Velxio"
        webView.load(URLRequest(url: URL(string: "http://127.0.0.1:\(port)/")!))
    }

    // MARK: - Actions

    @objc func reload(_ sender: Any?) { webView.reload() }

    @objc func openInBrowser(_ sender: Any?) {
        NSWorkspace.shared.open(URL(string: "http://127.0.0.1:\(port)/")!)
    }

    @objc func restartServer(_ sender: Any?) {
        serverProcess?.terminate()
        serverProcess = nil
        showLoading("Restarting Velxio…")
        port = findFreePort(start: 8137)
        startServer()
        poll(120)
    }

    // MARK: - UI

    func showLoading(_ message: String) {
        let html = """
        <!doctype html><meta charset="utf-8">
        <style>
          html,body{height:100%;margin:0;background:#0d0d0f;color:#d8d8d8;
            font:14px -apple-system,BlinkMacSystemFont,"SF Pro Text",sans-serif;
            display:flex;align-items:center;justify-content:center}
          .box{text-align:center;line-height:1.7}
          .ring{width:34px;height:34px;margin:0 auto 22px;border-radius:50%;
            border:3px solid #2a2a30;border-top-color:#007acc;animation:spin 1s linear infinite}
          @keyframes spin{to{transform:rotate(360deg)}}
          h1{font-size:17px;font-weight:600;margin:0 0 8px;color:#fff}
          p{max-width:420px;white-space:pre-line;color:#9a9aa2}
        </style>
        <div class="box"><div class="ring"></div><h1>Velxio</h1><p>\(message)</p></div>
        """
        webView.loadHTMLString(html, baseURL: nil)
    }

    func showError(_ message: String) {
        let html = """
        <!doctype html><meta charset="utf-8">
        <style>
          html,body{height:100%;margin:0;background:#0d0d0f;color:#d8d8d8;
            font:14px -apple-system,BlinkMacSystemFont,sans-serif;
            display:flex;align-items:center;justify-content:center}
          .box{text-align:center;line-height:1.7;padding:40px}
          h1{font-size:16px;color:#ff6b6b;margin:0 0 10px}
          p{max-width:480px;white-space:pre-line;color:#9a9aa2}
        </style>
        <div class="box"><h1>Velxio could not start</h1><p>\(message)</p></div>
        """
        webView.loadHTMLString(html, baseURL: nil)
    }

    func buildMenu() {
        let main = NSMenu()
        let appItem = NSMenuItem()
        main.addItem(appItem)
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "About Velxio", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit Velxio", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu

        let viewItem = NSMenuItem()
        main.addItem(viewItem)
        let viewMenu = NSMenu(title: "View")
        viewMenu.addItem(withTitle: "Reload", action: #selector(reload(_:)), keyEquivalent: "r")
        viewMenu.addItem(withTitle: "Open in Browser", action: #selector(openInBrowser(_:)), keyEquivalent: "o")
        viewItem.submenu = viewMenu

        let serverItem = NSMenuItem()
        main.addItem(serverItem)
        let serverMenu = NSMenu(title: "Server")
        serverMenu.addItem(withTitle: "Restart Server", action: #selector(restartServer(_:)), keyEquivalent: "")
        serverItem.submenu = serverMenu

        NSApp.mainMenu = main
    }

    // MARK: - WKNavigationDelegate

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = navigationAction.request.url else { decisionHandler(.allow); return }
        let host = url.host ?? ""
        if ["127.0.0.1", "localhost", "::1"].contains(host) || ["about", "data", "blob"].contains(url.scheme ?? "") {
            decisionHandler(.allow)
        } else if ["http", "https", "mailto"].contains(url.scheme ?? "") {
            NSWorkspace.shared.open(url)
            decisionHandler(.cancel)
        } else {
            decisionHandler(.allow)
        }
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
