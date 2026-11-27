import CoreGraphics

@main
enum GroupNavigationChecks {
    static func main() {
        let ordered = ["editor", "chat", "notes", "terminal"]
        let reps: [String: CGWindowID] = ["editor": 11, "chat": 21, "notes": 31, "terminal": 41]
        let local: Set<CGWindowID> = [10, 11, 12, 20, 21, 30, 31, 41]
        func selected(_ reps: [String: CGWindowID], reserved: Set<CGWindowID>) -> [CGWindowID] {
            WindowManager.availableRepresentatives(order: ordered, representatives: reps, local: local, reserved: reserved)
        }
        precondition(selected(reps, reserved: [10, 20]) == [11, 21, 31])
        precondition(selected(reps, reserved: [11, 20]) == [21, 31])
        precondition(selected(reps, reserved: [11, 21, 31]).isEmpty)
        var remote = reps
        remote["chat"] = 22
        precondition(selected(remote, reserved: []) == [11, 31])
        var ambiguous = reps
        ambiguous["notes"] = nil
        precondition(selected(ambiguous, reserved: []) == [11, 21])
        precondition(WindowManager.availableRepresentatives(order: ["editor", "editor", "notes"],
            representatives: reps, local: local, reserved: []) == [11, 31])
        print("6 exact representative and reservation checks passed")
    }
}
