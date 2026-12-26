use crate::pinyin_data::char_pinyin;
use crate::store::{Session, TranscriptLine};
use serde::{Deserialize, Serialize};
use std::borrow::Cow;
use std::collections::HashSet;

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct SearchHit {
    pub session_id: String,
    pub session_title: String,
    pub line_id: Option<String>,
    pub t: Option<f64>,
    pub kind: String, // "line" | "notes" | "title"
    pub text: String,
    pub translation: Option<String>,
    pub homophone_match: bool,
}

// Keep syllables separate: the final "an" of "shan" is not the word 安.
// Retain Latin letters and digits in mixed queries such as "API 质押".
#[derive(PartialEq)]
enum Sound {
    Han(&'static str),
    Literal(char),
}

fn sounds(text: &str) -> impl Iterator<Item = Sound> + '_ {
    text.chars()
        .filter(|c| !c.is_whitespace())
        .map(|c| char_pinyin(c).map_or_else(|| Sound::Literal(c.to_ascii_lowercase()), Sound::Han))
}

struct Matcher {
    lower: String,
    case_sensitive: bool,
    phonetic: Vec<Sound>,
    buffer: Vec<Sound>,
}

impl Matcher {
    fn new(query: &str) -> Self {
        let lower = query.to_lowercase();
        Self {
            case_sensitive: lower == query.to_uppercase(),
            lower,
            phonetic: if query.chars().any(|c| char_pinyin(c).is_some()) {
                sounds(query).collect()
            } else {
                Vec::new()
            },
            buffer: Vec::new(),
        }
    }

    fn direct(&self, text: &str) -> bool {
        text.contains(&self.lower)
            || (!self.case_sensitive && text.to_lowercase().contains(&self.lower))
    }

    fn homophone(&mut self, text: &str) -> bool {
        if self.phonetic.is_empty() || text.is_ascii() {
            return false;
        }
        self.buffer.clear();
        self.buffer.extend(sounds(text));
        self.buffer
            .windows(self.phonetic.len())
            .any(|w| w == self.phonetic)
    }

    fn line<'a>(&mut self, line: &'a TranscriptLine) -> Option<(Cow<'a, str>, bool)> {
        let shown = if line
            .fixes
            .as_ref()
            .is_some_and(|fixes| fixes.iter().any(|f| f.is_applied()))
        {
            Cow::Owned(line.shown())
        } else {
            Cow::Borrowed(line.src.as_str())
        };
        let changed = shown != line.src;
        if self.direct(&shown)
            || (changed && self.direct(&line.src))
            || line.dst.as_deref().is_some_and(|t| self.direct(t))
        {
            Some((shown, false))
        } else if self.homophone(&shown) || (changed && self.homophone(&line.src)) {
            Some((shown, true))
        } else {
            None
        }
    }
}

pub fn search_sessions(
    sessions: &[Session],
    query: &str,
    session_id: Option<&str>,
) -> Vec<SearchHit> {
    let q = query.trim();
    if q.is_empty() {
        return Vec::new();
    }
    let mut matcher = Matcher::new(q);
    let mut hits = Vec::new();
    for s in sessions {
        if session_id.is_some_and(|id| s.id != id) {
            continue;
        }
        let title = s.display_title();
        search_notes(s, &title, &mut matcher, &mut hits);

        for line in &s.lines {
            if let Some((shown, homophone_match)) = matcher.line(line) {
                hits.push(SearchHit {
                    session_id: s.id.clone(),
                    session_title: title.clone(),
                    line_id: Some(line.id.clone()),
                    t: Some(line.t),
                    kind: "line".into(),
                    text: shown.into_owned(),
                    translation: line.dst.clone(),
                    homophone_match,
                });
            }
        }
    }
    hits
}

fn search_notes(s: &Session, title: &str, matcher: &mut Matcher, hits: &mut Vec<SearchHit>) {
    let mut seen = HashSet::new();
    let mut add = |kind: &str, text: &str, t: Option<f64>| {
        let direct = matcher.direct(text);
        if (direct || matcher.homophone(text))
            && seen.insert((text.to_owned(), t.map(f64::to_bits)))
        {
            hits.push(SearchHit {
                session_id: s.id.clone(),
                session_title: title.to_owned(),
                line_id: None,
                t,
                kind: kind.into(),
                text: text.to_owned(),
                translation: None,
                homophone_match: !direct,
            });
        }
    };
    add("title", title, None);
    let Some(notes) = &s.notes else { return };
    add("notes", &notes.summary, None);
    for topic in &notes.topics {
        add(
            "notes",
            &format!("{} — {}", topic.title, topic.summary),
            Some(topic.start),
        );
        for (i, point) in topic.points.iter().enumerate() {
            add("notes", point, topic.point_time(i).or(Some(topic.start)));
        }
        if let Some(fishbone) = &topic.fishbone {
            add("notes", &fishbone.question, Some(topic.start));
            for branch in &fishbone.branches {
                add(
                    "notes",
                    &format!("{} — {}", branch.label, branch.detail),
                    branch.t.or(Some(topic.start)),
                );
            }
        }
    }
    for item in notes.conclusions.iter().chain(&notes.todos) {
        add("notes", &item.with_owner(), item.t);
    }
    for term in &notes.terms {
        let mut text = format!("{} — {}", term.name, term.note);
        if !term.heard.is_empty() {
            text.push_str(&format!("（{}）", term.heard.join("、")));
        }
        add("notes", &text, None);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use chrono::Utc;

    fn meeting() -> Session {
        Session {
            id: "20261116-000100".into(),
            title: "技术讨论".into(),
            started_at: Utc::now(),
            ended_at: Some(Utc::now()),
            lines: vec![
                TranscriptLine {
                    id: "1".into(),
                    t: 10.0,
                    speaker: "them".into(),
                    src: "我们需要解除制压才能继续".into(),
                    dst: Some("We need to unstake to continue".into()),
                    src_lang: "zh-CN".into(),
                    dst_lang: "en".into(),
                    voice: None,
                    via: Some("system".into()),
                    fixes: None,
                },
                TranscriptLine {
                    id: "2".into(),
                    t: 20.0,
                    speaker: "them".into(),
                    src: "今天天气不错".into(),
                    dst: None,
                    src_lang: "zh-CN".into(),
                    dst_lang: "en".into(),
                    voice: None,
                    via: Some("system".into()),
                    fixes: None,
                },
            ],
            has_audio: false,
            notes: None,
            renamed: Some(true),
            voice_names: None,
            source_file: None,
            source_path: None,
            importing: None,
            room: None,
        }
    }

    #[test]
    fn homophone_search_finds_misrecognized_chinese_words() {
        let hits = search_sessions(&[meeting()], "质押", None);
        assert_eq!(hits.len(), 1);
        assert_eq!(hits[0].line_id.as_deref(), Some("1"));
        assert!(hits[0].homophone_match);
    }

    #[test]
    fn phonetic_search_requires_whole_syllables_and_honours_corrections() {
        use crate::store::LineFix;
        let mut s = meeting();
        s.lines.truncate(1);
        s.lines[0].src = "长安街的 API".into();
        s.lines[0].fixes = Some(vec![LineFix {
            from: "长安街".into(),
            to: "中山路".into(),
            ask: None,
            off: None,
            user: Some(true),
        }]);
        let sessions = [s];
        // "an" is a suffix of "shan", but not a separate syllable in it.
        assert!(search_sessions(&sessions, "岸路", None).is_empty());
        assert_eq!(
            search_sessions(&sessions, "中山路", None)[0].text,
            "中山路的 API"
        );
        assert!(search_sessions(&sessions, "钟山路", None)[0].homophone_match);
        assert!(!search_sessions(&sessions, "长安街", None)[0].homophone_match);
        assert_eq!(search_sessions(&sessions, "  api  ", None).len(), 1);
        assert_eq!(search_sessions(&sessions, "unstake", None).len(), 1);
        assert!(search_sessions(&sessions, "api", Some("other")).is_empty());
        assert!(search_sessions(&sessions, "   ", None).is_empty());
    }

    #[test]
    fn notes_surface_matched_points_owners_and_terms_with_specific_times() {
        use crate::store::{MeetingNotes, NoteItem, NoteTerm, NoteTopic};
        let mut s = meeting();
        s.notes = Some(MeetingNotes {
            summary: "讨论排期".into(),
            topics: vec![NoteTopic {
                start: 8.0,
                title: "复盘".into(),
                points: vec!["确认排期".into()],
                point_times: Some(vec![Some(12.0)]),
                ..Default::default()
            }],
            todos: vec![NoteItem {
                text: "更新排期".into(),
                owner: Some("小云".into()),
                t: Some(23.0),
                ..Default::default()
            }],
            conclusions: vec![NoteItem {
                text: "按时上线".into(),
                ..Default::default()
            }],
            terms: vec![NoteTerm {
                name: "C++".into(),
                note: "语言".into(),
                heard: vec!["西加加".into()],
            }],
            ..Default::default()
        });
        let sessions = [s];
        let hits = search_sessions(&sessions, "排期", None);
        assert_eq!(
            hits.iter().map(|h| h.t).collect::<Vec<_>>(),
            [None, Some(12.0), Some(23.0)]
        );
        assert!(hits[1].text.contains("确认排期"));
        assert!(
            search_sessions(&sessions, "小云", None)[0]
                .text
                .contains("更新排期")
        );
        assert!(search_sessions(&sessions, "上限", None)[0].homophone_match);
        assert_eq!(search_sessions(&sessions, "技术讨论", None).len(), 1);
        assert!(
            search_sessions(&sessions, "西加加", None)[0]
                .text
                .contains("C++")
        );
        assert_eq!(search_sessions(&sessions, "c++", None).len(), 1);
    }
}
