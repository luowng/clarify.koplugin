--[[--
Recorded Gemini generateContent response fixtures for AskReader automated tests.
--]]

local F = {}

-- 1. Standard successful JSON answer + 2 contextual follow-up chips
F.SUCCESS_JSON = [[{
  "candidates": [
    {
      "content": {
        "parts": [
          {
            "text": "{\"answer\": \"Here, 'the Rubicon' refers to Julius Caesar's point-of-no-return crossing in 49 BC. The narrator uses it to show that once the letter is sent, there is no going back to their earlier quiet arrangement.\", \"followups\": [\"Why the risk?\", \"Simpler\"]}"
          }
        ],
        "role": "model"
      },
      "finishReason": "STOP"
    }
  ]
}]]

-- 2. Follow-up response JSON
F.FOLLOWUP_JSON = [[{
  "candidates": [
    {
      "content": {
        "parts": [
          {
            "text": "{\"answer\": \"Sending the letter publicly commits him to a side, which could cost him his position if the plan fails.\", \"followups\": [\"Who benefits?\", \"Key tension?\"]}"
          }
        ],
        "role": "model"
      },
      "finishReason": "STOP"
    }
  ]
}]]

-- 3. Malformed JSON output (plain prose instead of JSON object)
F.MALFORMED_JSON_FALLBACK = [[{
  "candidates": [
    {
      "content": {
        "parts": [
          {
            "text": "This phrase means he accepted an **irreversible decision** despite knowing the danger."
          }
        ],
        "role": "model"
      },
      "finishReason": "STOP"
    }
  ]
}]]

-- 4. Response with hidden thought part (part.thought == true) mixed before the answer
F.WITH_THOUGHT_PART = [[{
  "candidates": [
    {
      "content": {
        "parts": [
          {
            "thought": true,
            "text": "SECRET INTERNAL REASONING: The user highlighted an idiom, let me think carefully..."
          },
          {
            "text": "{\"answer\": \"It is an idiom meaning to face an unavoidable consequence calmly.\", \"followups\": [\"Origin of phrase?\", \"Simpler\"]}"
          }
        ],
        "role": "model"
      },
      "finishReason": "STOP"
    }
  ]
}]]

-- 5. Response with Markdown formatting inside answer field
F.MARKDOWN_HEAVY = [[{
  "candidates": [
    {
      "content": {
        "parts": [
          {
            "text": "{\"answer\": \"## Meaning\\n\\nThis means **total commitment** with *no retreat* and `zero` hesitation.\\n- First, he burns the bridge.\\n- Second, see [details](https://example.com).\", \"followups\": [\"**Simpler**\", \"`Context`\"]}"
          }
        ],
        "role": "model"
      },
      "finishReason": "STOP"
    }
  ]
}]]

-- 6. Safety block at promptFeedback level
F.SAFETY_PROMPT_BLOCK = [[{
  "promptFeedback": {
    "blockReason": "SAFETY"
  }
}]]

-- 7. Safety block at candidate finishReason level
F.SAFETY_CANDIDATE_BLOCK = [[{
  "candidates": [
    {
      "finishReason": "SAFETY"
    }
  ]
}]]

-- 8. Recitation block
F.RECITATION_BLOCK = [[{
  "candidates": [
    {
      "finishReason": "RECITATION"
    }
  ]
}]]

-- 9. MAX_TOKENS with empty parts (e.g. thinking consumed entire budget)
F.MAX_TOKENS_EMPTY = [[{
  "candidates": [
    {
      "content": {
        "parts": [
          {
            "thought": true,
            "text": "Thinking ran out of tokens..."
          }
        ],
        "role": "model"
      },
      "finishReason": "MAX_TOKENS"
    }
  ]
}]]

-- 10. MAX_TOKENS with partial text
F.MAX_TOKENS_PARTIAL = [[{
  "candidates": [
    {
      "content": {
        "parts": [
          {
            "text": "The author is drawing a parallel between the siege and"
          }
        ],
        "role": "model"
      },
      "finishReason": "MAX_TOKENS"
    }
  ]
}]]

-- 11. Standard Gemini API error body
F.ERROR_400 = [[{
  "error": {
    "code": 400,
    "message": "Invalid argument in request payload.",
    "status": "INVALID_ARGUMENT"
  }
}]]

F.ERROR_403 = [[{
  "error": {
    "code": 403,
    "message": "API key not valid. Please pass a valid API key.",
    "status": "PERMISSION_DENIED"
  }
}]]

F.ERROR_404 = [[{
  "error": {
    "code": 404,
    "message": "models/gemini-old is not found.",
    "status": "NOT_FOUND"
  }
}]]

F.ERROR_429 = [[{
  "error": {
    "code": 429,
    "message": "Resource has been exhausted (e.g. check quota).",
    "status": "RESOURCE_EXHAUSTED"
  }
}]]

F.ERROR_503 = [[{
  "error": {
    "code": 503,
    "message": "The service is currently unavailable.",
    "status": "UNAVAILABLE"
  }
}]]

return F
