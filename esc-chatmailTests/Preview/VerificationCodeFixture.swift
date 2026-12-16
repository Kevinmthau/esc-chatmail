import Foundation

/// A sign-in code email as a magazine's site sent it (debug package 2026-12-16), with the sender
/// and the code changed: two nested tables, the code in a large letter-spaced paragraph, a
/// hidden preheader, and a plain part that puts the code in a sentence.
enum VerificationCodeFixture {
    static let subject = "Your Example sign-in code"
    static let senderName = "Example Magazine"
    static let senderEmail = "hello@mail.example.com"
    static let code = "482913"

    static let plainText = """
    Your Example sign-in code is \(code).

    Enter it on the sign-in page. It works for 10 minutes and only in the browser where you asked for it.

    If you didn't ask to sign in, you can ignore this email. Nobody can sign in without the code.
    """

    static let html = """
    <!doctype html>
    <html lang="en">
      <head>
        <meta charset="utf-8" />
        <title>Your Example sign-in code</title>
      </head>
      <body style="margin:0;padding:0;background:#f6f5f2;color:#111;">
        <div style="display:none;max-height:0;overflow:hidden;">Enter it to sign in. It works for 10 minutes.</div>
        <table role="presentation" width="100%" style="background:#f6f5f2;">
          <tr>
            <td align="center" style="padding:40px 16px;">
              <table role="presentation" width="100%" style="max-width:440px;background:#ffffff;">
                <tr>
                  <td style="padding:32px;">
                    <p style="font-size:13px;text-transform:uppercase;">Example</p>
                    <p style="font-size:16px;">Your sign-in code is:</p>
                    <p style="font-size:32px;font-weight:600;letter-spacing:0.3em;">\(code)</p>
                    <p style="font-size:14px;color:#555;">
                      Enter it on the sign-in page. It works for 10 minutes and only in the browser where you asked for it.
                    </p>
                    <p style="font-size:14px;color:#555;">
                      If you didn't ask to sign in, you can ignore this email. Nobody can sign in without the code.
                    </p>
                  </td>
                </tr>
              </table>
            </td>
          </tr>
        </table>
      </body>
    </html>
    """
}
