import Foundation

/// A BuildingLink package notification from an apartment building's front desk, as it reached
/// the Mac's chat on 2026-12-02: a "To:" line naming the unit and building, the event line, the
/// event description with the desk's comment, BuildingLink's footer, and its app and Alexa
/// badges. Transcribed from the rendered email (the source was not available), with the labels
/// and values split across table cells and joined by no-break spaces, so the reader is tested
/// against a layout less tidy than the text the chat showed. The building, unit, staff name,
/// sender address and tracking numbers are made up: the repository is public, so the real
/// mail's values stay out of it.
///
/// Kept beside the preview tests rather than in `TestSupport/Fixtures/`, whose edits trigger
/// the web CI.
enum BuildingLinkNotificationFixture {
    static let senderName = "100 Main Street"
    static let senderEmail = "frontdesk@example.net"
    static let amazonSubject = "You have an Amazon delivery."
    static let fedExSubject = "You have a FedEx delivery."

    static let amazonDescription = "Amazon TBA123456789012, Additional Comment: Placed by the service door."
    static let fedExDescription = "Fedex TRK# 123456789012, Additional Comment: Placed by the service door."

    static func html(
        verb: String = "closed",
        staffName: String = "Sam Rivera",
        dateTime: String = "12/02/2026 14:35",
        description: String = amazonDescription,
        quotedLeadIn: String = ""
    ) -> String {
        """
        <html>
        <body>
        \(quotedLeadIn)
        <table width="600" cellpadding="0" cellspacing="0" style="font-family: 'Times New Roman', serif; font-size: 9pt;">
          <tr><td><b>To:</b>&nbsp;</td><td>4,5B, 100 Main Street</td></tr>
          <tr><td colspan="2">&nbsp;</td></tr>
          <tr><td colspan="2">The following Event has been \(verb) by:&nbsp;&nbsp;\(staffName) on \(dateTime)</td></tr>
          <tr><td colspan="2">&nbsp;</td></tr>
          <tr><td colspan="2">Event Description:&nbsp;&nbsp;\(description)</td></tr>
        </table>
        <p style="font-size: 7pt;">This is an automatic notification from BuildingLink. Do not reply to this E-mail. Don't want to receive these emails? <a href="https://www.buildinglink.com/V2/Tenant/Profile/NotificationPreferences.aspx">Click here to adjust your notification preferences.</a></p>
        <hr>
        <table width="600" style="font-family: Arial, sans-serif; font-size: 8pt;">
          <tr><td align="center">Go mobile with the BuildingLink Resident App!<br>
            <a href="https://apps.apple.com/us/app/buildinglink/id1024128745"><img src="https://www.buildinglink.com/images/email/appstore.png" alt="Download on the App Store" width="80" height="24"></a>
            <a href="https://play.google.com/store/apps/details?id=com.buildinglink.mainapp"><img src="https://www.buildinglink.com/images/email/googleplay.png" alt="Get it on Google Play" width="80" height="24"></a>
          </td></tr>
          <tr><td align="center" bgcolor="#e5e5e5">BuildingLink is Alexa enabled!<br>
            <img src="https://www.buildinglink.com/images/email/alexa.png" alt="Just ask amazon alexa" width="100" height="24">
          </td></tr>
        </table>
        </body>
        </html>
        """
    }
}
