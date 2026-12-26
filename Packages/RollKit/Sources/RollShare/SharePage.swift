import Foundation

/// The static page of a share. Every share has its own copy beside its files, so an old link keeps the page that fits it.
public enum SharePage {
    /// The names, content types and bytes, in the order of the upload: `index.html` is last, so the page never opens
    /// without its parts. A browser runs a script only when the storage serves it with the content type of this list.
    public static let files: [(name: String, contentType: String, data: Data)] = [
        ("share.css", css, Data(PackageResources.share_css)),
        ("words.js", script, Data(PackageResources.words_js)),
        ("format.js", script, Data(PackageResources.format_js)),
        ("files.js", script, Data(PackageResources.files_js)),
        ("viewer.js", script, Data(PackageResources.viewer_js)),
        ("share.js", script, Data(PackageResources.share_js)),
        ("index.html", "text/html; charset=utf-8", Data(PackageResources.index_html)),
    ]

    private static let css = "text/css; charset=utf-8"
    private static let script = "text/javascript; charset=utf-8"
}
