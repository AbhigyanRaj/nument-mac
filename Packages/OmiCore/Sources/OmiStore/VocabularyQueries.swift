import GRDB

extension OmiDatabase {
    /// Names the owner uses (people, aliases, projects, fact objects such as repo names), most relevant first.
    /// Feeds the speech recognizers' vocabulary; empty on any error.
    public func vocabularyNames() async -> [String] {
        (try? await writer.read { d -> [String] in
            var out: [String] = []
            out += (try? String.fetchAll(d, sql: "SELECT display_name FROM contact ORDER BY interaction_count DESC LIMIT 40")) ?? []
            out += (try? String.fetchAll(d, sql: "SELECT DISTINCT target_display FROM alias WHERE target_display IS NOT NULL LIMIT 30")) ?? []
            out += (try? String.fetchAll(d, sql: "SELECT name FROM project ORDER BY rowid DESC LIMIT 30")) ?? []
            out += (try? String.fetchAll(d, sql: """
                SELECT object_text FROM fact WHERE deleted_at IS NULL AND superseded_by IS NULL AND object_text IS NOT NULL
                  AND length(object_text) BETWEEN 2 AND 30 ORDER BY importance DESC, created_at DESC LIMIT 30
                """)) ?? []
            return out
        }) ?? []
    }
}
