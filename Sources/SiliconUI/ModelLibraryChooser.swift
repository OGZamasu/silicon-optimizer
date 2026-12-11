import AppKit
import SiliconCatalog

/// The one model-library folder picker, shared by Settings → Models and the Decisions pane.
///
/// Decisions needs it because Laya installs only into a library the owner has chosen on
/// purpose, and a disabled Install button that pointed at Settings without a way to get
/// there was a dead end. Choosing the default library's own folder is a valid choice: it
/// sets the location explicitly without moving anything.
@MainActor
enum ModelLibraryChooser {
    /// Shows the folder panel and, when a folder is chosen, makes it the model library.
    /// Returns whether one was chosen.
    @discardableResult
    static func choose(
        for model: AppModel,
        message: String = "Where should downloaded models be stored?"
    ) -> Bool {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.prompt = "Choose"
        panel.message = message
        panel.directoryURL = model.settings.resolvedModelLibraryDirectory
            ?? ModelLibrary.defaultRoot
        guard panel.runModal() == .OK, let url = panel.url else { return false }
        model.settings.modelLibraryDirectory = url.path
        // Settings saves on change only while its own window is showing; this is also
        // reached from Decisions, so save here rather than relying on that.
        _ = model.settings.save()
        Task { await model.applyModelLibrarySettings() }
        return true
    }
}
