import SwiftUI
import UniformTypeIdentifiers
import FluidCraftMesh
import FluidCraftSolver
import FluidCraftPost
import FluidCraftFoam

@main
struct FluidCraftApp: App {
    @State private var ws = Workspace()
    @State private var updates = Updates()
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate

    var body: some Scene {
        WindowGroup("FluidCraft") {
            ContentView(ws: ws)
                .frame(minWidth: 1100, minHeight: 700)
                .onAppear { delegate.ws = ws }
        }
        .defaultSize(width: 1560, height: 980)
        .windowToolbarStyle(.unified)
        .commands {
            CommandGroup(after: .appInfo) {
                if updates.isAvailable {
                    Button("Check for Updates…") { updates.checkForUpdates() }.disabled(!updates.canCheck)
                }
            }
            CommandGroup(replacing: .newItem) {
                Button("New Case") { ws.newCase() }.keyboardShortcut("n")
                Button("Open Case…") { ws.openCase() }.keyboardShortcut("o")
                Menu("Open Recent") {
                    ForEach(ws.recentCases, id: \.self) { u in
                        Button(u.deletingPathExtension().lastPathComponent) { ws.openCase(url: u) }
                    }
                    Divider()
                    Button("Clear Menu") { NSDocumentController.shared.clearRecentDocuments(nil) }
                }
                Divider()
                Button("Import Mesh…") { ws.chooseMeshFile() }
                    .keyboardShortcut("i")
                Button("Import CAD for Analysis…") { ws.chooseCADFileForAnalysis() }
                    .keyboardShortcut("i", modifiers: [.command, .shift])
                    .disabled(ws.isMeshing || ws.isRunning)
                Menu("CAD Samples") {
                    ForEach(CADSample.allCases) { sm in
                        Button(sm.title) { ws.chooseCADSample(sm) }
                    }
                }
                .disabled(ws.isMeshing || ws.isRunning || !GmshDriver.isAvailable)
            }
            CommandGroup(replacing: .undoRedo) {
                // setup, module and surface edits (WorkspaceUndo); typing undo while text is edited
                Button(ws.undoMenu.undoTitle) { ws.undoFromMenu() }
                    .keyboardShortcut("z").disabled(!ws.undoMenu.canUndo)
                Button(ws.undoMenu.redoTitle) { ws.redoFromMenu() }
                    .keyboardShortcut("z", modifiers: [.command, .shift]).disabled(!ws.undoMenu.canRedo)
            }
            CommandGroup(replacing: .saveItem) {
                // replacing .saveItem removes the standard Close; closing the case's window asks
                // about unsaved changes and running jobs (WorkspaceClosing)
                Button("Close") { NSApp.keyWindow?.performClose(nil) }.keyboardShortcut("w")
                Button("Save Case & Data") { ws.saveCase(as: false) }.keyboardShortcut("s")
                Button("Save Case & Data As…") { ws.saveCase(as: true) }.keyboardShortcut("s", modifiers: [.command, .shift])
                Divider()
                Button("Export Report…") { ws.chooseReport() }.keyboardShortcut("r", modifiers: [.command, .shift]).disabled(ws.mesh == nil)
                Menu("Export") {
                    Button("Interactive 3D Web Page…") { ws.chooseWebPage() }
                    Button("Solution to ParaView (.vtu)…") { ws.exportVTK() }
                    Button("Cell Data (CSV)…") { ws.exportCSV() }
                    Button("Mesh as Fluent .msh…") { ws.exportFluentMesh() }
                    Button("OpenFOAM Case…") { ws.exportFoamCase() }
                }
                .disabled(ws.mesh == nil)
            }
            CommandMenu("Solve") {
                Button("Initialize") { ws.initialize() }.disabled(ws.mesh == nil || ws.isRunning)
                Button("Calculate") { ws.calculate() }.disabled(ws.mesh == nil || ws.isRunning)
                Button("Stop") { ws.stop() }.disabled(!ws.isRunning).keyboardShortcut(".", modifiers: .command)
                Divider()
                Button("Write OpenFOAM Case") { ws.writeFoamCase() }.disabled(ws.mesh == nil || ws.isRunning)
                Button("Load OpenFOAM Results") { ws.loadFoamResults() }.disabled(ws.mesh == nil || ws.isRunning)
                Button("Open OpenFOAM Case in ParaView") { ws.openFoamInParaView() }
            }
            CommandMenu("Tutorials") {
                ForEach(TutorialCatalog.core) { t in
                    Button(t.title) { ws.loadTutorial(t) }.disabled(t.needsGmsh && !GmshDriver.isAvailable)
                }
            }
            HelpCommands(ws: ws)
        }
        Settings {
            SettingsView(updates: updates)
        }
        Window("FluidCraft Guide", id: "guide") {
            GuideView()
        }
        .defaultSize(width: 1000, height: 780)
        .restorationBehavior(.disabled)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    var ws: Workspace?
    func applicationWillFinishLaunching(_ notification: Notification) { LegacyPreferences.migrate() }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    /// Running work and unsaved changes are asked about first (Workspace.shouldQuit).
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        ws?.shouldQuit() ?? .terminateNow
    }
    /// Nothing FluidCraft started is left running: a mesher, or an OpenFOAM stage still stopping.
    func applicationWillTerminate(_ notification: Notification) { FoamProcess.terminateAll() }
    func application(_ application: NSApplication, open urls: [URL]) {
        guard let u = urls.first else { return }
        if CasePackage.isCase(u) { ws?.openCase(url: u) } else { ws?.importMesh(url: u) }
    }
}

struct SettingsView: View {
    let updates: Updates
    @AppStorage("fluidcraft.settingsTab") private var tab = "general"
    @AppStorage("fluidcraft.cadConverter") private var converter = ""
    var body: some View {
        TabView(selection: $tab) {
            general.tabItem { Label("General", systemImage: "gearshape") }.tag("general")
            ToolsSettingsView().tabItem { Label("Tools", systemImage: "shippingbox") }.tag("tools")
            AISettingsView().tabItem { Label { Text("AI") } icon: { Image(nsImage: FluidCraftIcons.ai) } }.tag("ai")
            MachineLearningSettingsView().tabItem { Label("Machine Learning", systemImage: "chart.line.downtrend.xyaxis") }.tag("ml")
        }
        .frame(width: 680)
    }
    var general: some View {
        Form {
            Section("Native CAD formats") {
                TextField("Converter command", text: $converter, prompt: Text("/path/to/ExchangerConv -i {input} -e {output}"))
                    .textFieldStyle(.roundedBorder)
                Text("SolidWorks, CATIA, Parasolid, Creo/NX, Inventor, Solid Edge, Rhino, ACIS, JT and IFC files are converted to STEP by this program, run directly without a shell ({input} and {output} are replaced by the file paths; quote words that contain spaces). It is stored in FluidCraft's preferences, never in case files. Leave empty to import STEP/IGES exported from those systems instead.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            UpdateSettingsSection(updates: updates)
            LabeledContent("Metal GPU (graphics)", value: MTLCreateSystemDefaultDevice()?.name ?? "none")
            Text("OpenFOAM, Gmsh, ParaView and Python are found, checked and installed in the Tools tab.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding()
        .frame(width: 560)
    }
}

import Metal
