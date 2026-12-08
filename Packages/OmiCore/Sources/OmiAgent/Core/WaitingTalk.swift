import Foundation

/// What Omi says while a slow step runs: about the step itself ("Checking your calendar."), varied, never the same
/// line twice in a row, and nothing at all for steps that finish fast. Replaces the one-size "On it.".
public enum WaitingTalk {
    private static let lines: [(prefix: String, en: [String], hi: [String])] = [
        ("calendar.", ["Checking your calendar.", "Let me look at your calendar.", "Pulling up your schedule."],
         ["कैलेंडर देख रहा हूँ।", "एक सेकंड, शेड्यूल देखता हूँ।"]),
        ("gmail.", ["Looking through your mail.", "Checking your inbox.", "Going through your email."],
         ["मेल देख रहा हूँ।", "इनबॉक्स चेक करता हूँ।"]),
        ("mail.", ["Checking Mail.", "Looking through your mail."], ["मेल देख रहा हूँ।"]),
        ("files.find", ["Looking for it.", "Searching your files.", "Let me find that."], ["ढूँढ रहा हूँ।", "फ़ाइलें देखता हूँ।"]),
        ("files.", ["Working on the files.", "One sec, sorting the files."], ["फ़ाइलों पर काम कर रहा हूँ।"]),
        ("shell.run", ["Running that now.", "One sec, working on it.", "Give me a second."], ["एक सेकंड, चला रहा हूँ।", "बस एक पल।"]),
        ("script.run", ["Doing it in the app.", "One moment."], ["ऐप में कर रहा हूँ।", "एक पल।"]),
        ("computer.do", ["Doing it on screen.", "Working on screen now.", "Clicking through it."], ["स्क्रीन पर कर रहा हूँ।"]),
        ("web.search", ["Let me look that up.", "Checking the web.", "Looking it up."], ["देखता हूँ।", "एक सेकंड, सर्च करता हूँ।"]),
        ("web.", ["Opening it.", "Pulling that up."], ["खोल रहा हूँ।"]),
        ("chrome.", ["Opening it in Chrome.", "Pulling that up."], ["क्रोम में खोल रहा हूँ।"]),
        ("youtube.", ["Finding the video.", "Pulling it up on YouTube."], ["वीडियो ढूँढ रहा हूँ।"]),
        ("spotify.", ["Getting the music on.", "Finding it on Spotify."], ["गाना लगा रहा हूँ।"]),
        ("notes.", ["Writing the note.", "Making the note."], ["नोट बना रहा हूँ।"]),
        ("reminders.", ["Adding it.", "Setting that reminder."], ["रिमाइंडर लगा रहा हूँ।"]),
        ("whatsapp.", ["Opening WhatsApp.", "Checking WhatsApp."], ["व्हाट्सऐप देख रहा हूँ।"]),
        ("dev.", ["Setting up the project.", "Getting the coding agent going."], ["प्रोजेक्ट सेट कर रहा हूँ।"]),
        ("github.", ["Checking GitHub.", "Looking at the repo."], ["GitHub देख रहा हूँ।"]),
        ("meeting", ["Looking at the meeting.", "Going through the notes."], ["मीटिंग देख रहा हूँ।"]),
        ("memory.", ["Let me think back.", "Checking what I know."], ["याद करता हूँ।"]),
        ("timeline.", ["Looking back through your day.", "Checking what you had open."], ["देखता हूँ आपने क्या खोला था।"]),
        ("skill.run", ["Doing it the way you showed me.", "Running your steps."], ["जैसे आपने सिखाया, वैसे कर रहा हूँ।"]),
    ]
    private static let generic = (en: ["One sec.", "Give me a moment.", "Working on it."], hi: ["एक सेकंड।", "बस एक पल।"])
    private static let last = OmiFoundationLock()

    /// A short line for the first slow tool; `hindi` for Hindi/Hinglish turns.
    public static func line(for tools: [String], hindi: Bool) -> String {
        let tool = tools.first ?? ""
        let pool = lines.first(where: { tool.hasPrefix($0.prefix) }).map { hindi ? $0.hi : $0.en } ?? (hindi ? generic.hi : generic.en)
        return last.next(from: pool)
    }
}

/// Remembers the last line so the same one never plays twice in a row.
final class OmiFoundationLock: @unchecked Sendable {
    private let lock = NSLock()
    private var previous = ""
    func next(from pool: [String]) -> String {
        lock.lock(); defer { lock.unlock() }
        let choices = pool.count > 1 ? pool.filter { $0 != previous } : pool
        let pick = choices.randomElement() ?? pool[0]
        previous = pick
        return pick
    }
}
