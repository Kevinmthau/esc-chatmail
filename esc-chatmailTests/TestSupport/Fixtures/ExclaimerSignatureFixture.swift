import Foundation

/// Anonymized reproduction of an Outlook reply whose Exclaimer-generated signature stayed in
/// the chat bubble and ran together in the conversation list (debug package 2026-12-19).
/// Names, the firm, the street, the city, the phone numbers, the addresses, the link and
/// template identifiers and the wording of the reply are invented; the markup is the
/// message's own: Outlook's `elementToProof` lines, then a `<div>` holding five directly
/// nested tables with no `<tbody>`, rows wrapped in `font-size:0` and set to 13.33px again
/// inside, each field of a row in a cell of its own ("Fort&nbsp;Wayne,&nbsp;" | "IN&nbsp;" |
/// "46802"), Exclaimer's hidden `font-family:remialcxesans` marker alone in the name row's
/// third cell, and Outlook's `divRplyFwdMsg` header above the quoted reply.
enum ExclaimerSignatureFixture {
    static let html = #"""
<html>
<head>
<meta http-equiv="Content-Type" content="text/html; charset=utf-8">
<style type="text/css" style="display:none;"> P {margin-top:0;margin-bottom:0;} </style>
</head>
<body dir="ltr">
<div class="elementToProof" style="font-family: Aptos, Aptos_EmbeddedFont, Aptos_MSFontService, Calibri, Helvetica, sans-serif; font-size: 11pt; color: rgb(0, 0, 0);">
Thanks - once it is signed, I will send it to the lender to countersign.</div>
<div class="elementToProof" style="font-family: Aptos, Aptos_EmbeddedFont, Aptos_MSFontService, Calibri, Helvetica, sans-serif; font-size: 11pt; color: rgb(0, 0, 0);">
<br>
</div>
<div class="elementToProof" style="font-family: Aptos, Aptos_EmbeddedFont, Aptos_MSFontService, Calibri, Helvetica, sans-serif; font-size: 11pt; color: rgb(0, 0, 0);">
We were waiting on the signed NDA before sharing the diligence files, and will keep you posted once they have reviewed them.</div>
<div dir="ltr" style="mso-line-height-rule:exactly;-webkit-text-size-adjust:100%;font-size:1px;direction:ltr;"><table dir="ltr" role="presentation" cellpadding="0" cellspacing="0" border="0" style="width:100%;direction:ltr;border-collapse:collapse;font-size:1px;"><tr style="font-size:0;"><td align="left" style="vertical-align:top;"><table role="presentation" cellpadding="0" cellspacing="0" border="0" style="border-collapse:collapse;font-size:0;"><tr style="font-size:0;"><td align="left" style="padding:0;vertical-align:top;"><table role="presentation" cellpadding="0" cellspacing="0" border="0" style="border-collapse:collapse;font-size:0;color:#000001;font-style:normal;font-weight:400;white-space:nowrap;"><tr style="font-size:0;"><td align="left" style="vertical-align:top;"><table role="presentation" cellpadding="0" cellspacing="0" border="0" style="border-collapse:collapse;font-size:0;"><tr style="font-size:0;"><td align="left" style="padding:10px 0 0;vertical-align:top;"><table role="presentation" cellpadding="0" cellspacing="0" border="0" style="border-collapse:collapse;font-size:0;color:#E30613;font-style:normal;font-weight:700;white-space:nowrap;"><tr style="font-size:13.33px;"><td align="left" style="vertical-align:top;font-family:Arial;">Avery&nbsp;</td><td align="left" style="vertical-align:top;font-family:Arial;">Fenwick</td><td style="font-size:0;"><span style="font-family:remialcxesans;font-size:1px;color:#FFFFFF;line-height:1px;">&#8203;<span style="font-family:&#39;template-Ab12Cd34Ef56Gh78Ij90Kl&#39;;">&#8203;</span><span style="font-family:&#39;zone-1&#39;;">&#8203;</span><span style="font-family:&#39;zones-AQ&#39;;">&#8203;</span></span></td></tr></table></td></tr></table></td></tr><tr style="font-size:13.33px;"><td align="left" style="vertical-align:top;font-family:Arial;">Director</td></tr><tr style="font-size:13.33px;"><td align="left" style="vertical-align:top;font-family:Arial;">Northwind&nbsp;Capital&nbsp;Markets</td></tr><tr style="font-size:0;"><td align="left" style="vertical-align:top;"><table role="presentation" cellpadding="0" cellspacing="0" border="0" style="width:100%;border-collapse:collapse;font-size:0;"><tr style="font-size:13.33px;color:#000001;font-style:normal;font-weight:400;white-space:nowrap;"><td align="left" style="vertical-align:top;font-family:Arial;">500&nbsp;Example&nbsp;Ave,&nbsp;4th&nbsp;Floor</td></tr><tr style="font-size:0;"><td align="left" style="vertical-align:top;"><table role="presentation" cellpadding="0" cellspacing="0" border="0" style="border-collapse:collapse;font-size:0;color:#000001;font-style:normal;font-weight:400;white-space:nowrap;"><tr style="font-size:13.33px;"><td align="left" style="vertical-align:top;font-family:Arial;">Fort&nbsp;Wayne,&nbsp;</td><td align="left" style="vertical-align:top;font-family:Arial;">IN&nbsp;</td><td align="left" style="vertical-align:top;font-family:Arial;">46802</td></tr></table></td></tr><tr style="font-size:0;"><td align="left" style="vertical-align:top;"><table role="presentation" cellpadding="0" cellspacing="0" border="0" style="border-collapse:collapse;font-size:0;color:#000001;font-style:normal;font-weight:400;white-space:nowrap;"><tr style="font-size:13.33px;"><td align="left" style="vertical-align:top;font-family:Arial;">T&nbsp;</td><td align="left" style="vertical-align:top;font-family:Arial;">+1&nbsp;212&nbsp;555&nbsp;0147</td></tr></table></td></tr><tr style="font-size:0;"><td align="left" style="vertical-align:top;"><table role="presentation" cellpadding="0" cellspacing="0" border="0" style="border-collapse:collapse;font-size:0;color:#000001;font-style:normal;font-weight:400;white-space:nowrap;"><tr style="font-size:13.33px;"><td align="left" style="vertical-align:top;font-family:Arial;">M&nbsp;</td><td align="left" style="vertical-align:top;font-family:Arial;">+1&nbsp;516&nbsp;555&nbsp;0199</td></tr></table></td></tr><tr style="font-size:0;"><td align="left" style="vertical-align:top;"><table role="presentation" cellpadding="0" cellspacing="0" border="0" style="border-collapse:collapse;font-size:0;color:#0563C1;font-style:normal;font-weight:400;white-space:nowrap;"><tr style="font-size:13.33px;"><td align="left" style="padding:0 0 25px;vertical-align:top;font-family:Arial;"><a href="mailto:Avery.Fenwick@northwind.example" target="_blank" id="LPlnk000001" style="text-decoration:underline;color:#0563C1;">Avery.Fenwick@northwind.example<br /></a></td></tr></table></td></tr></table></td></tr></table></td></tr><tr style="font-size:0;"><td style="padding:0;">&nbsp;</td></tr></table></td></tr></table></div><div id="appendonsend"></div>
<hr style="display:inline-block;width:98%" tabindex="-1">
<div id="divRplyFwdMsg" dir="ltr"><font face="Calibri, sans-serif" style="font-size:11pt" color="#000000"><b>From:</b> Jordan Example &lt;jordan@example.test&gt;<br>
<b>Sent:</b> Friday, December 18, 2026 6:32 PM<br>
<b>To:</b> Fenwick, Avery &lt;avery.fenwick@northwind.example&gt;<br>
<b>Subject:</b> Re: Introduction</font>
<div>&nbsp;</div>
</div>
<div>
<div>No problem - just sent!</div>
</div>
</body>
</html>
"""#

    static let expectedChatText = """
    Thanks - once it is signed, I will send it to the lender to countersign.

    We were waiting on the signed NDA before sharing the diligence files, and will keep you posted once they have reviewed them.
    """

    static let expectedSnippet = "Thanks - once it is signed, I will send it to the lender to countersign. " +
        "We were waiting on the signed NDA before sharing the diligence files, and will keep you posted once they have reviewed them."

    /// What the bubble showed before the fix: every row of the signature, the firm and the
    /// street joined by unwrap.
    static let leakedChatText = expectedChatText + """


    Avery Fenwick

    Director

    Northwind Capital Markets 500 Example Ave, 4th Floor

    Fort Wayne, IN 46802

    T +1 212 555 0147

    M +1 516 555 0199

    Avery.Fenwick@northwind.example
    """

    /// What the conversation list showed before the fix: the two rows the snippet's
    /// `font-size:0` rule left, run together.
    static let leakedSnippet = expectedSnippet + " DirectorNorthwind Capital Markets"

    /// The signature's own `<div>`, from its opening tag through the nest's last `</table>`
    /// and the `</div>` after it.
    static var signatureBlockHTML: String {
        let start = html.range(of: #"<div dir="ltr" style="mso-line-height-rule:exactly"#)!.lowerBound
        let end = html.range(of: #"<div id="appendonsend">"#)!.lowerBound
        return String(html[start..<end])
    }

    /// The signature's tables as a layout table's cell holds them, with no `<div>` between, so
    /// the unbroken nest of tables is the layout table, under a greeting: `above` and `below`
    /// are its other rows.
    static func nestInALayoutTable(above: String = "", below: String = "") -> String {
        let block = signatureBlockHTML
        let start = block.range(of: "<table")!.lowerBound
        let end = block.range(of: "</table>", options: .backwards)!.upperBound
        return "<div>Hi Jordan,</div><table>" + above + "<tr><td>" + String(block[start..<end]) + "</td></tr>" + below + "</table>"
    }

    /// The marker as it is written: one span holding zero-width spaces and three empty spans.
    static var markerHTML: String {
        let start = html.range(of: #"<span style="font-family:remialcxesans"#)!.lowerBound
        let end = html.range(of: "</span></span>", range: start..<html.endIndex)!.upperBound
        return String(html[start..<end])
    }
}
