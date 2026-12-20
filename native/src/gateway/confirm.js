// Core supplies a fixed script and passes the review text only on standard input.
ObjC.import('Foundation')
function run() {
    const data = $.NSFileHandle.fileHandleWithStandardInput.readDataToEndOfFile
    const text = ObjC.unwrap($.NSString.alloc.initWithDataEncoding(data, $.NSUTF8StringEncoding))
    const app = Application.currentApplication()
    app.includeStandardAdditions = true
    try {
        const answer = app.displayDialog(text, {
            withTitle: 'Omni Core · MCP', buttons: ['Hủy', 'Cho phép'],
            defaultButton: 'Hủy', cancelButton: 'Hủy', givingUpAfter: 90
        })
        if (!answer.gaveUp && answer.buttonReturned === 'Cho phép') return 'approve'
    } catch (_) {}
    return 'cancel'
}
