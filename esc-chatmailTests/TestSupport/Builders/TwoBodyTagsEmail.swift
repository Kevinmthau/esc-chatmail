import Foundation

/// An email whose body is opened twice, as newsletter templates do it: in a comment only Outlook
/// for Windows reads, and in a part hidden from Outlook.
enum TwoBodyTagsEmail {
    static func html(bodyStyle: String = "") -> String {
        """
        <!DOCTYPE html><html><head><title></title></head>
        <!--[if mso]>
        <body class="mso">
        <![endif]-->
        <!--[if !mso]><!-->
        <body class="full-padding" style="margin: 0;padding: 0;\(bodyStyle)">
        <!--<![endif]-->
        <table class="wrapper"><tr><td><p>Your statement is ready.</p></td></tr></table></body></html>
        """
    }

    /// `html` as Outlook for Windows reads its conditional comments: what is in the ones for it,
    /// and nothing of the parts hidden from it.
    static func asOutlookReads(_ html: String) -> String {
        html
            .replacingOccurrences(of: #"<!--\[if !mso\]><!-->[\s\S]*?<!--<!\[endif\]-->"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"<!--\[if mso\]>([\s\S]*?)<!\[endif\]-->"#, with: "$1", options: .regularExpression)
    }
}
