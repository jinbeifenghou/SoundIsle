import SwiftUI
import Cocoa
import ServiceManagement

final class LoginItem: ObservableObject {
    private let service = SMAppService.mainApp
    private let initialized = "loginDefaultApplied"
    @Published private(set) var status = SMAppService.mainApp.status
    @Published var error: String?

    func configure() {
        // Only apply the default once. A later removal in System Settings is intentional.
        guard !UserDefaults.standard.bool(forKey: initialized) else { return }
        if status == .notRegistered || status == .notFound { setEnabled(true) }
        if status == .enabled || status == .requiresApproval {
            UserDefaults.standard.set(true, forKey: initialized)
        }
    }
    func refresh() { status = service.status }
    func setEnabled(_ enabled: Bool) {
        refresh()
        if enabled && status == .requiresApproval {
            SMAppService.openSystemSettingsLoginItems()
            return
        }
        do {
            if enabled && status != .enabled { try service.register() }
            if !enabled && status != .notRegistered { try service.unregister() }
            UserDefaults.standard.set(true, forKey: initialized)
        } catch {
            self.error = error.localizedDescription
        }
        refresh()
    }
}

struct Source: Identifiable, Equatable {
    let id: String
    let name: String
    let icon: NSImage
    let playing: Bool
    let ids: [NSNumber]
}

final class Mixer: ObservableObject {
    @Published var apps = [Source]()
    @Published var volume = UserDefaults.standard.dictionary(forKey: "levels") as? [String: Double] ?? [:]
    @Published var muted = Set(UserDefaults.standard.stringArray(forKey: "muted") ?? [])
    @Published var output = ""
    @Published var master = -1.0
    @Published var errors = [String: String]()
    @Published var bypass = false
    private var device: UInt32 = 0
    private var routes = [String: Route]()
    private var selections = [String: [NSNumber]]()
    private var started = [String: Date]()
    private var icons = [String: NSImage]()
    private var timer: Timer?
    private var dragging = false
    private let scanQueue = DispatchQueue(label: "local.soundisle.scan", qos: .userInitiated)
    private var scanning = false
    private var needsScan = false
    private var latest = [Source]()
    private var scrolling = false
    private var settle: DispatchWorkItem?

    func scrollChanged(_ active: Bool) {
        settle?.cancel()
        if active { scrolling = true; return }
        guard scrolling else { return }
        // Let the native elastic return finish before changing row positions.
        let work = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            self.scrolling = false
            if self.apps != self.latest { self.apps = self.latest }
        }
        settle = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: work)
    }

    init() {
        observePlayback { [weak self] in self?.refresh() }
        // Populate the first frame before the popover sizes itself.
        let initialDevice = outputDevice()
        watchProcesses()
        apply(initialDevice, deviceName(initialDevice) ?? "无输出设备",
              Double(masterVolume(initialDevice)), audioApps() ?? [:])
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.refresh() }
    }
    func refresh() {
        if dragging { return }
        if scanning { needsScan = true; return }
        scanning = true
        scanQueue.async { [weak self] in
            let d = outputDevice()
            let entries = audioApps() ?? [:]
            watchProcesses()
            let name = deviceName(d) ?? "无输出设备"
            let v = Double(masterVolume(d))
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.scanning = false
                guard !self.dragging else { return }
                self.apply(d, name, v, entries)
                if self.needsScan { self.needsScan = false; self.refresh() }
            }
        }
    }
    private func apply(_ d: UInt32, _ name: String, _ v: Double, _ entries: [String:[AnyHashable:Any]]) {
        if device != d {
            stopAll()
            device = d
        }
        if output != name {output = name}
        if master != v {master = v}
        var list = [Source]()
        for (id, info) in entries {
            guard let name = info["name"] as? String, let path = info["path"] as? String,
                  let ids = info["ids"] as? [NSNumber], let playing = info["playing"] as? Bool else { continue }
            if !playing && volume[id] == nil && !muted.contains(id) &&
                (path.contains("/CoreServices/") || path.contains("/Library/") || path.contains("/Contents/")) { continue }
            if icons[id] == nil {
                icons[id] = path.isEmpty ? NSImage(systemSymbolName:"app",accessibilityDescription:nil) : NSWorkspace.shared.icon(forFile:path)
            }
            list.append(Source(id:id, name:name, icon:icons[id] ?? NSImage(),playing:playing,ids:ids.sorted { $0.intValue < $1.intValue }))
        }
        list.sort {
            if $0.playing != $1.playing {return $0.playing}
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
        latest = list
        if !scrolling && apps != list {apps = list}
        for key in Array(selections.keys) where !list.contains(where: {$0.id == key}) { release(key) }
        for app in list { sync(app) }
    }
    func level(_ id:String) -> Double { muted.contains(id) ? 0 : volume[id] ?? 1 }
    func edit(_ active:Bool) {
        dragging = active
        if !active { refresh() }
    }
    func change(_ app:Source, _ value:Double) {
        muted.remove(app.id)
        volume[app.id] = (value * 100).rounded() / 100
        save()
        if let current = latest.first(where: { $0.id == app.id }) { sync(current) }
    }
    func toggle(_ app:Source) {
        if level(app.id) == 0 {
            muted.remove(app.id)
            if volume[app.id] == 0 {volume[app.id] = 1}
        } else {muted.insert(app.id)}
        save()
        if let current = latest.first(where: { $0.id == app.id }) { sync(current) }
    }
    func changeMaster(_ value:Double) {
        if setMaster(device, Float(value)) {master = value}
    }
    private func save() {
        UserDefaults.standard.set(volume,forKey:"levels")
        UserDefaults.standard.set(Array(muted),forKey:"muted")
    }
    private func sync(_ app:Source) {
        let key = app.id
        let gain = Float(level(key))
        guard !bypass, gain < 1, device != 0, app.playing else {
            if selections[key] != nil {release(key)}
            return
        }
        if selections[key] != app.ids {
            release(key)
            selections[key] = app.ids
            let route = Route()
            if let error = connectRoute(route,app.ids,device,gain) {
                errors[key] = error
            } else {
                routes[key] = route
                started[key] = Date()
            }
        } else if let route = routes[key] {
            route.adjust(gain)
            if !route.live && Date().timeIntervalSince(started[key] ?? Date()) > 3 {
                route.stop()
                routes[key] = nil
                errors[key] = "音频流不可用，请检查权限和双声道输出"
            }
        }
    }
    private func release(_ key:String) {
        routes.removeValue(forKey:key)?.stop()
        selections[key] = nil
        started[key] = nil
        errors[key] = nil
    }
    func stopAll() { for key in Array(selections.keys) {release(key)} }
    func reset() {stopAll(); volume.removeAll(); muted.removeAll(); save()}
    func pause() { bypass.toggle();stopAll();refresh() }
    func retry() {stopAll();refresh()}
}

let seaGreen = Color(red:0.08,green:0.57,blue:0.55)
struct Panel: View {
    @ObservedObject var mixer:Mixer
    @ObservedObject var login:LoginItem
    @State private var search = ""
    @State private var activeOnly = false
    @State private var help = false
    var filtered:[Source] {
        mixer.apps.filter { (!activeOnly || $0.playing) && (search.isEmpty || $0.name.localizedCaseInsensitiveContains(search)) }
    }
    func percent(_ value:Double) -> some View {
        Text("\(Int((value*100).rounded()))%").font(.system(size:12,weight:.medium).monospacedDigit()).foregroundColor(.secondary).frame(width:43,alignment:.trailing)
    }
    func row(_ app:Source) -> some View {
        let value = mixer.level(app.id)
        return HStack(spacing:11) {
            Image(nsImage:app.icon).resizable().frame(width:36,height:36)
            VStack(spacing:2) {
                HStack(spacing:6) {
                    Text(app.name).fontWeight(.medium).lineLimit(1)
                    if app.playing { Image(systemName:"waveform").font(.caption).foregroundColor(seaGreen).help("音频流已启动") }
                    Spacer()
                    percent(value)
                }
                Slider(value:Binding(get:{mixer.level(app.id)},set:{mixer.change(app,$0)}),in:0...1,onEditingChanged:mixer.edit)
                    .controlSize(.small).accessibilityLabel(app.name)
                if let error = mixer.errors[app.id] {
                    Text(error).font(.caption).foregroundColor(.orange).frame(maxWidth:.infinity,alignment:.leading)
                }
            }
            Button {mixer.toggle(app)} label:{
                Image(systemName:value == 0 ? "speaker.slash.fill" : "speaker.wave.2.fill")
                    .foregroundColor(value == 0 ? .orange : .secondary).frame(width:26,height:30).contentShape(Rectangle())
            }.help(value == 0 ? "取消静音" : "静音")
        }.padding(.vertical,10).padding(.horizontal,17)
        .contextMenu { Button("恢复至 100%"){mixer.change(app,1)} }
    }
    var body: some View {
        VStack(spacing:0) {
            HStack {
                Image(nsImage:NSApp.applicationIconImage).resizable().frame(width:30,height:30).accessibilityHidden(true)
                Text("声屿").font(.system(size:17,weight:.semibold))
                Spacer()
                Button {mixer.pause()} label:{
                    Label(mixer.bypass ? "恢复调音" : "暂停调音",systemImage:mixer.bypass ? "play.fill" : "pause.fill")
                        .font(.system(size:11,weight:.medium)).padding(.horizontal,10).padding(.vertical,5)
                        .background(Capsule().fill(Color.secondary.opacity(0.11)))
                }
                Button {help.toggle()} label:{Image(systemName:"questionmark.circle").font(.title3)}.popover(isPresented:$help) {
                    VStack(alignment:.leading,spacing:10) {
                        Text("应用音量").font(.headline)
                        Text("先在应用中播放声音，再调整滑块。100% 保留原音量，其他数值按比例衰减。波形图标表示应用已打开音频流。")
                        Text("首次调音需要允许系统音频录制。声屿只在内存中处理声音，不保存录音。授权后如无声，请暂停调音并重新打开声屿。")
                        Button("打开录制权限设置"){
                            NSWorkspace.shared.open(URL(string:"x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
                        }.foregroundColor(seaGreen)
                    }.frame(width:255).fixedSize(horizontal:false,vertical:true).padding()
                }
            }.padding(16)
            VStack(spacing:7) {
                HStack {
                    Image(systemName:"hifispeaker.2.fill").foregroundColor(seaGreen)
                    Text(mixer.output).fontWeight(.semibold).lineLimit(1)
                    Spacer()
                    if mixer.master >= 0 { percent(mixer.master) }
                }
                if mixer.master >= 0 {
                    Slider(value:Binding(get:{max(0,mixer.master)},set:mixer.changeMaster),in:0...1,onEditingChanged:mixer.edit).accessibilityLabel("系统音量")
                } else { Text("此设备不支持调节系统音量").font(.caption).foregroundColor(.secondary) }
            }.padding(13).background(RoundedRectangle(cornerRadius:12).fill(seaGreen.opacity(0.10))).padding(.horizontal,15)
            HStack {
                Image(systemName:"magnifyingglass").foregroundColor(.secondary)
                TextField("搜索应用",text:$search).textFieldStyle(.plain)
                if !search.isEmpty { Button {search=""} label:{Image(systemName:"xmark.circle.fill")} }
                Picker("",selection:$activeOnly) {
                    Text("全部").tag(false)
                    Text("播放中").tag(true)
                }.labelsHidden().pickerStyle(.segmented).frame(width:127)
            }.padding(16)
            Divider()
            if filtered.isEmpty {
                VStack(spacing:10){
                    Image(systemName:"waveform").font(.largeTitle)
                    Text(search.isEmpty ? "在应用中播放声音后，它会出现在这里" : "没有匹配的应用")
                }.foregroundColor(.secondary).frame(maxWidth:.infinity,maxHeight:.infinity)
            } else {
                ScrollView(.vertical) {
                    // Measure the short list once, so rubber-banding never changes
                    // the estimated document height at the top of the viewport.
                    VStack(spacing:0) {
                        ForEach(filtered){app in
                            row(app).overlay(alignment:.bottom) {
                                Divider().padding(.leading,62)
                            }
                        }
                    }
                    .fixedSize(horizontal:false,vertical:true)
                    .transaction { $0.animation = nil }
                }.disabled(mixer.bypass).opacity(mixer.bypass ? 0.5 : 1)
            }
            Divider()
            HStack {
                if !mixer.errors.isEmpty { Button("重试"){mixer.retry()}.foregroundColor(.orange) }
                else { Text(mixer.bypass ? "已暂停 · 使用原音量" : "\(mixer.apps.filter{$0.playing}.count) 个应用播放中").foregroundColor(.secondary) }
                Spacer()
                if login.status == .requiresApproval {
                    Button("允许自启"){SMAppService.openSystemSettingsLoginItems()}.foregroundColor(.orange)
                } else {
                    Toggle("开机自启", isOn:Binding(get:{login.status == .enabled},set:login.setEnabled))
                        .toggleStyle(.switch).controlSize(.mini).help("登录 Mac 后在菜单栏启动声屿")
                }
                Divider().frame(height:12)
                Button("全部恢复 100%"){mixer.reset()}
                Divider().frame(height:12)
                Button("退出"){NSApp.terminate(nil)}
            }.font(.system(size:12)).padding(.horizontal,17).padding(.vertical,13)
        }.buttonStyle(.plain).tint(seaGreen).frame(width:374,height:518)
        .alert("无法更新登录项",isPresented:Binding(get:{login.error != nil},set:{if !$0 {login.error = nil}})) {
            Button("打开系统设置"){SMAppService.openSystemSettingsLoginItems()}
            Button("关闭",role:.cancel){}
        } message: { Text(login.error ?? "") }
        .onReceive(NotificationCenter.default.publisher(for: NSScrollView.willStartLiveScrollNotification)) { _ in
            mixer.scrollChanged(true)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSScrollView.didEndLiveScrollNotification)) { _ in
            mixer.scrollChanged(false)
        }
        .onDisappear { mixer.scrollChanged(false) }
    }
}
final class Delegate:NSObject,NSApplicationDelegate {
    let login = LoginItem()
    var item:NSStatusItem!
    let pop = NSPopover()
    var mixer:Mixer!
    func applicationDidFinishLaunching(_ notification:Notification) {
        let event = NSAppleEventManager.shared().currentAppleEvent
        let atLogin = event?.paramDescriptor(forKeyword: AEKeyword(keyAEPropData))?.enumCodeValue == OSType(keyAELaunchedAsLogInItem)
        login.configure()
        mixer = Mixer()
        item = NSStatusBar.system.statusItem(withLength:NSStatusItem.squareLength)
        item.button?.image = NSImage(systemSymbolName:"slider.vertical.3",accessibilityDescription:"声屿")
        item.button?.toolTip = "声屿 · 应用音量"
        item.button?.target = self
        item.button?.action = #selector(show)
        pop.behavior = .transient
        pop.contentViewController = NSHostingController(rootView:Panel(mixer:mixer,login:login))
        if atLogin { return }
        // Control Center's Open App action should reveal the mixer on cold launch too.
        DispatchQueue.main.async { [weak self] in
            if let self = self, !self.pop.isShown { self.show() }
        }
    }
    @objc func show(){
        if pop.isShown {pop.performClose(nil);return}
        guard let button = item.button else {return}
        login.refresh()
        mixer.refresh()
        NSApp.activate(ignoringOtherApps:true)
        pop.show(relativeTo:button.bounds,of:button,preferredEdge:.minY)
        pop.contentViewController?.view.window?.makeKey()
    }
    func applicationShouldHandleReopen(_ sender:NSApplication,hasVisibleWindows flag:Bool)->Bool {
        if !pop.isShown {show()}
        return true
    }
    func applicationWillTerminate(_ notification:Notification){mixer.stopAll()}
}
if CommandLine.arguments.contains("--test") { exit(Int32(testAudio())) }
if CommandLine.arguments.contains("--login-status") {
    print("Login item enabled:", SMAppService.mainApp.status == .enabled, "status:", SMAppService.mainApp.status.rawValue)
    exit(0)
}
let app = NSApplication.shared
let delegate = Delegate()
app.delegate = delegate
app.run()
