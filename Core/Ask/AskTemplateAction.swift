import Foundation
import GRDB

/// Payload for the template entry in ASK-R's registry; persisted with its existing card receipt.
struct AskTemplatePlan: Codable {
    let uid: String
    let before: RecapTemplate?
    let beforeStamp: Int64?
    let name: String
    let outline: String
    var appliedStamp: Int64?
    var after: RecapTemplate { .init(uid: uid, name: name, outline: outline, role: before?.role) }
    var change: String {
        let target = before.map { "Edit \($0.name)" } ?? "Create named template"
        let previous = before.map { "Before\nName: \($0.name)\nOutline:\n\($0.outline)\n\n" } ?? ""
        // A named template is used only by recording rules that choose it; never promise more.
        let effect = before?.role != nil ? "Future recaps use this outline. Existing recaps keep their format."
            : before != nil ? "Future recaps from recording rules that use it get this outline. Existing recaps keep their format."
            : "No recap uses it until a recording rule chooses it. Defaults and recording rules stay as they are."
        return target + "\n\n" + previous + "After\nName: \(name)\nOutline:\n\(outline)\n\n" + effect
    }
    var encoded: String { get throws { String(decoding: try JSONEncoder().encode(self), as: UTF8.self) } }
    static func decode(_ action: AskAction) throws -> Self { try JSONDecoder().decode(Self.self, from: Data(action.target.utf8)) }
}

extension AskRecapActions {
    private var templates: RecapTemplateStore { RecapTemplateStore(database: database, now: now) }
    private func stamp(_ db: Database, _ uid: String) throws -> Int64? {
        try Int64.fetchOne(db, sql: "SELECT updated_at FROM recap_template WHERE uid=?", arguments: [uid])
    }
    func proposeTemplate(_ db: Database, arguments: [String: String], exchangeID: Int64) throws -> String {
        guard let requestedUID = arguments["uid"], let name = arguments["name"], let outline = arguments["outline"] else { throw AskActionError.badArguments }
        try RecapTemplates.validate(name: name)
        try RecapTemplates.validate(outline: outline)
        let before = try templates.template(db, uid: requestedUID)
        guard requestedUID.isEmpty || before != nil else { throw AskRecapError.reason("This template is unavailable. Ask again with an existing template uid.") }
        if let role = before?.role, name != RecapTemplates.defaultName(role) {
            throw AskRecapError.reason("Keep the permanent template's name; edit its outline instead.")
        }
        let plan = AskTemplatePlan(uid: requestedUID.isEmpty ? UUID().uuidString : requestedUID,
                                   before: before, beforeStamp: try stamp(db, requestedUID), name: name, outline: outline)
        let uid = UUID().uuidString
        try db.execute(sql: "INSERT INTO ask_action(uid,exchange_id,kind,title,target,detail) VALUES(?,?,?,?,?,?)",
                       arguments: [uid, exchangeID, AskRecapAction.saveTemplate.rawValue, name, try plan.encoded, plan.change])
        return uid
    }
    func applyTemplate(_ db: Database, _ action: AskAction) throws {
        var plan = try AskTemplatePlan.decode(action)
        guard try templates.template(db, uid: plan.uid) == plan.before, try stamp(db, plan.uid) == plan.beforeStamp else {
            throw AskRecapError.reason("This template changed or was deleted. Ask again to review its current text before saving.")
        }
        try templates.save(db, uid: plan.uid, name: plan.name, outline: plan.outline, creating: plan.before == nil)
        plan.appliedStamp = try stamp(db, plan.uid)
        try db.execute(sql: "UPDATE ask_action SET state='added',target=?,detail=? WHERE uid=?",
                       arguments: [try plan.encoded, "Saved Template\n\n" + plan.change, action.uid])
    }
    func undoTemplate(_ db: Database, _ action: AskAction) throws {
        let plan = try AskTemplatePlan.decode(action)
        guard try templates.template(db, uid: plan.uid) == plan.after, try stamp(db, plan.uid) == plan.appliedStamp else {
            throw AskRecapError.reason("This template changed after saving. Undo would overwrite newer edits.")
        }
        if let before = plan.before {
            try templates.save(db, uid: before.uid, name: before.name, outline: before.outline, creating: false)
        } else {
            try templates.removeCreated(db, uid: plan.uid)
        }
        try db.execute(sql: "UPDATE ask_action SET state='undone',detail=? WHERE uid=?", arguments: ["Undone\n\n" + plan.change, action.uid])
    }
}
