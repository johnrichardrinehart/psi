#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum MessageRole {
    User,
    Assistant,
    ToolCall,
    ToolResult,
    Custom,
    BranchSummary,
    CompactionSummary,
}

impl MessageRole {
    pub fn from_name(name: &str) -> Self {
        match name {
            "user" => Self::User,
            "assistant" => Self::Assistant,
            "tool-call" => Self::ToolCall,
            "tool-result" => Self::ToolResult,
            "branch-summary" => Self::BranchSummary,
            "compaction-summary" => Self::CompactionSummary,
            _ => Self::Custom,
        }
    }

    pub fn as_str(self) -> &'static str {
        match self {
            Self::User => "user",
            Self::Assistant => "assistant",
            Self::ToolCall => "tool-call",
            Self::ToolResult => "tool-result",
            Self::Custom => "custom",
            Self::BranchSummary => "branch-summary",
            Self::CompactionSummary => "compaction-summary",
        }
    }
}

pub struct Message {
    pub role: MessageRole,
    pub text: String,
    pub data_json: Option<String>,
}

pub struct Session {
    pub messages: Vec<Message>,
    pub token_prefix: Vec<usize>,
    pub id: Option<String>,
    pub path: Option<String>,
    pub parent_id: Option<String>,
}

fn estimate_tokens(text: &str) -> usize {
    if text.is_empty() {
        return 0;
    }
    text.len().div_ceil(4)
}

fn calibrate_tokens(pi_tokens: usize) -> usize {
    if pi_tokens > (usize::MAX - 199) / 221 {
        return usize::MAX;
    }
    (221 * pi_tokens).div_ceil(200)
}

impl Session {
    pub fn new() -> Self {
        Self {
            messages: Vec::new(),
            token_prefix: vec![0],
            id: None,
            path: None,
            parent_id: None,
        }
    }

    pub fn append(
        &mut self,
        role: MessageRole,
        text: String,
        data_json: Option<String>,
        token_estimate: Option<usize>,
    ) {
        let est = token_estimate.unwrap_or_else(|| calibrate_tokens(estimate_tokens(&text)));
        let prev = *self.token_prefix.last().unwrap_or(&0);
        self.token_prefix.push(prev.saturating_add(est));
        self.messages.push(Message {
            role,
            text,
            data_json,
        });
    }

    pub fn clear(&mut self) {
        self.messages.clear();
        self.token_prefix.clear();
        self.token_prefix.push(0);
    }

    pub fn count(&self) -> usize {
        self.messages.len()
    }

    pub fn token_estimate_from(&self, start_index: usize) -> usize {
        let count = self.messages.len();
        if count == 0 {
            return 0;
        }
        let start = start_index.max(1);
        if start > count {
            return 0;
        }
        self.token_prefix[count] - self.token_prefix[start - 1]
    }

    pub fn keep_recent_by_tokens(&self, target_tokens: usize) -> usize {
        let count = self.messages.len();
        if count == 0 {
            return 0;
        }
        let total = self.token_prefix[count];
        if target_tokens >= total {
            return count;
        }
        let threshold = total - target_tokens;
        let mut lo = 0usize;
        let mut hi = count;
        while lo < hi {
            let mid = lo + (hi - lo) / 2;
            if self.token_prefix[mid] < threshold {
                lo = mid + 1;
            } else {
                hi = mid;
            }
        }
        let start = (lo + 1).min(count);
        count - start + 1
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn session_token_prefix_and_keep_recent() {
        let mut s = Session::new();
        s.append(MessageRole::User, "hello".into(), None, Some(10));
        s.append(MessageRole::Assistant, "world".into(), None, Some(20));
        s.append(MessageRole::User, "again".into(), None, Some(30));
        assert_eq!(s.token_estimate_from(1), 60);
        assert_eq!(s.token_estimate_from(2), 50);
        assert_eq!(s.token_estimate_from(3), 30);
        assert_eq!(s.token_estimate_from(4), 0);
        assert_eq!(s.keep_recent_by_tokens(30), 1);
        assert_eq!(s.keep_recent_by_tokens(35), 1);
        assert_eq!(s.keep_recent_by_tokens(50), 2);
        assert_eq!(s.keep_recent_by_tokens(100), 3);
    }
}
