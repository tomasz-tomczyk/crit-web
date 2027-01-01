defmodule CritWeb.PageController do
  use CritWeb, :controller

  @features %{
    "inline-comments" => %{
      title: "Inline Comments",
      tagline: "Inline comments on plans and code diffs",
      description:
        "Click and drag line numbers to select a range, then leave a comment - just like a pull request review, but on any file your agent touched.",
      details: [
        "Select a single line or drag across multiple lines to highlight a range. A comment form appears immediately so you can start typing.",
        "Comments support markdown - use **bold**, *italic*, `inline code`, code blocks, links, and lists to format your feedback.",
        "Edit or delete any comment you've made. Each comment is anchored to the exact lines it references.",
        "On the hosted version (crit.md), multiple reviewers can comment on the same document. Each author's comments are color-coded by a unique hue so you can tell at a glance who said what."
      ],
      why_this_matters: [
        "AI coding agents are fast, but they're also opaque. When Claude Code or Cursor rewrites a function, you don't get a natural place to say \"this is wrong at line 12\" unless you're already in a PR workflow. Most people end up pasting chunks of code into the chat and hoping the agent understands which part they mean. That's slow and error-prone.",
        "Inline comments let you anchor feedback to the exact lines that need it. Instead of writing \"the error handling in the auth function looks wrong,\" you select lines 34-41 and leave a comment there. The agent reads the review file and knows precisely what you're reacting to. No ambiguity, no re-explaining context.",
        "This also matters when reviewing plans, not just code. If your agent writes a markdown spec or a step-by-step plan before executing, you can review that document the same way you'd review a PR. Comment on the parts that need changing, approve the parts that look right, and hand it back."
      ],
      how_crit_compares:
        "GitHub PR reviews have the same interaction model, but they require a repo, a branch, and a push — which doesn't fit a local planning loop where the document hasn't been committed yet. CodeRabbit and similar tools automate the review itself; Crit is for when you are the reviewer and you want structured control over what the agent does next."
    },
    "split-unified-diff" => %{
      title: "Git Diffs & Round Diffs",
      tagline: "See exactly what your agent changed",
      description:
        "Branch review shows git diffs with colored additions and deletions. Between review rounds, Crit shows what your agent changed in response to your comments. Toggle between split and unified views.",
      details: [
        "Toggle between split (side-by-side) and unified (inline) diff views with a single click. Your preference is remembered across rounds.",
        "Code files display git diff hunks with dual line numbers, expandable context, and colored backgrounds for additions and deletions.",
        "Between review rounds, changed sections are visually marked so you can quickly spot what your agent edited — in both markdown and code files. Navigate between changes with `n`/`N`.",
        "Comments from the previous round are carried forward. Resolved comments are marked, and open ones remain visible on the updated lines."
      ],
      why_this_matters: [
        "When an AI agent makes changes across 8 files, the question isn't just \"what changed\" — it's \"did it change the right things and only the right things.\" A flat file view doesn't answer that. You need colored diffs, line by line, so you can scan for unintended deletions or additions that crept in alongside the real changes.",
        "Round diffs are the part that's harder to find elsewhere. After you leave comments and the agent makes a second pass, you need to know what it actually did in response. Did it address your comment? Did it introduce something new while fixing something else? The diff between review rounds surfaces this clearly, without you manually diffing files or reading through git history.",
        "Split and unified view toggling is a small thing, but it matters. Split works better for structural changes where you want to see old and new side by side. Unified is faster to scan for line-level edits. Having both means you're not adapting to the tool."
      ],
      how_crit_compares:
        "Standard `git diff` in the terminal gives you unified diffs but no persistence, no comments, and no round-to-round comparison. Tools like Kaleidoscope and the GitHub diff viewer handle git diffs well but don't connect to an AI review loop. Crit's round diffs are specifically designed for iterative agent sessions, not one-time code review."
    },
    "ai-review-loop" => %{
      title: "AI Review Loop",
      tagline: "Review, hand off to your agent, iterate",
      description:
        "Leave comments, click Finish Review, and your agent is notified automatically via `crit listen`. The agent reads the review file, makes edits, and runs `crit go <port>` when done. Crit reloads with a diff, and you review again.",
      details: [
        "When you click \"Finish Review\", Crit writes the review file — structured comment data with per-file sections. Your agent is notified automatically if it was listening via `crit listen`.",
        "The prompt tells the agent to read the review file, address unresolved comments, and run `crit go <port>` when done. No copy-paste needed — `crit listen` delivers it directly.",
        "When the agent runs `crit go`, the browser starts a new round with a diff of what changed. Previous comments show as resolved or still open.",
        "Add new comments on the updated version and repeat. When all comments are resolved, Crit detects it and generates a clean confirmation prompt — the loop ends when you're satisfied."
      ],
      why_this_matters: [
        "The default interaction with AI coding agents is conversational: you type, it responds, you type again. That works for small tasks. For anything involving real code changes across multiple files, it breaks down because the conversation history gets long, context is lost, and you can't easily point back to \"that thing you changed in round 2.\"",
        "Crit replaces the conversation loop with a structured review loop. You review the output, leave comments on specific lines, submit Finish Review, and `crit listen` notifies the agent. The agent reads exactly what you wrote and where you wrote it, then runs `crit go` when it's done. You get a diff. You review again. The loop has a clear state at each step.",
        "This structure also makes it easier to stop and resume. The state lives in the review file, so if you close your terminal and come back the next day, the review is still there. You're not reconstructing context from a chat thread."
      ],
      how_crit_compares:
        "Most AI agent workflows treat human feedback as a free-text prompt injected into the conversation. That works, but it's informal — there's no enforced structure around what the human reviewed, what they approved, and what they asked to change. Crit externalizes that state into a file the agent reads directly, which is more reliable and easier to audit after the fact."
    },
    "vim-keybindings" => %{
      title: "Vim Keybindings",
      tagline: "Full keyboard-driven review workflow",
      description:
        "Vim keybindings for the full review workflow: navigate lines, leave comments, and finish reviews without ever touching the mouse. Built for developers who live in the terminal.",
      details: [
        "Use j/k to move between lines and blocks, n/N to jump between changes. The same motions you already know from vim.",
        "Press c to open the comment form on the current line. Type your feedback, then Ctrl+Enter to submit. Press Escape to cancel.",
        "Use e to edit an existing comment, d to delete it. Press f to finish the review and copy the prompt. Press t to toggle the table of contents.",
        "Press a to mark a file as viewed and o to collapse or expand it.",
        "Press Cmd+F (Ctrl+F off macOS) to find text across every file in the diff, including rows outside the viewport. Enter and Shift+Enter step through matches.",
        "Press ? at any time to see the full shortcut reference."
      ],
      why_this_matters: [
        "If you work in the terminal, switching to a mouse to click through a review breaks flow. You're already in a mental mode of reading and judging code; stopping to grab the mouse and drag through line numbers is friction that adds up across a long review session.",
        "Crit's keyboard navigation lets you move line by line with `j`/`k`, open a comment form with `c`, and submit — without touching the mouse at all. For developers who spend most of the day in Neovim or a terminal multiplexer, this makes Crit feel like it belongs in the same environment rather than being a browser tool you have to context-switch into.",
        "Finishing a review is also a keyboard action. When you're done, press `f` and the review closes. The whole loop, from opening Crit to handing off to the agent, can stay entirely keyboard-driven."
      ],
      how_crit_compares:
        "Web-based review tools like GitHub's PR interface and CodeRabbit's dashboard are mouse-first. There are browser extensions that add some keyboard navigation to GitHub reviews, but they're patchy and don't extend to tools outside of GitHub. Crit's keybindings are built in from the start, not bolted on."
    },
    "share-reviews" => %{
      title: "Share Reviews",
      tagline: "One-click public links for async collaboration",
      description:
        "Generate a public link with one click. Anyone with the link can view the document and add their own comments. Unpublish anytime to revoke access.",
      details: [
        "Click the Share button in Crit and a unique URL is generated instantly. Or share directly from the CLI with `crit share plan.md` — no browser needed.",
        "Anyone who opens the link sees the full document with all comments. They can add their own feedback without installing anything - it works in any browser.",
        "Each reviewer's comments are color-coded by a unique hue, making it easy to track who said what in a multi-person review.",
        "Use `crit share --qr` to print a QR code in the terminal for quick mobile access. Unpublish anytime with `crit unpublish`. Shared reviews auto-expire after 30 days of inactivity.",
        "A signed-in reviewer can finish with Comment, Approve or Request changes and an optional summary. Comments they save as drafts stay visible only to them until they send the response."
      ],
      why_this_matters: [
        "Before your agent writes a single line of code, you want to make sure the plan is right. But plans are often reviewed solo — you read the markdown, leave comments, and iterate. At some point you want a teammate, a tech lead, or a stakeholder to weigh in on the approach before the agent starts building.",
        "A share link lets you send the plan with all your inline comments intact. The person you send it to sees the same document with the same annotations, and they can add their own. That's useful for getting sign-off on an architecture decision, collecting feedback from someone who isn't in your terminal, or asking a colleague \"does this plan look right to you\" before the agent executes.",
        "The response comes back to the agent. Run `crit fetch --wait` and it waits until the remote reviewer finishes, then picks up their comments and response as if you had clicked Finish locally. `--until` limits which states end the wait, and `--timeout` gives up after a duration.",
        "Unpublishing is straightforward — use the Unpublish button in the UI or run `crit unpublish` from the terminal. Shared reviews also auto-expire after 30 days of inactivity, so nothing lingers indefinitely."
      ],
      how_crit_compares:
        "Google Docs and Notion let you share documents with comments, but they're not designed for reviewing structured plans with line-level precision. GitHub PR reviews support inline comments but require a repo and a push — your plan hasn't been committed yet. Crit share links are open — anyone with the URL can view and comment, no account needed."
    },
    "syntax-highlighting" => %{
      title: "Syntax Highlighting",
      tagline: "224 languages, the same highlighter as the Crit CLI",
      description:
        "Code files and fenced code blocks are highlighted with Shiki, the same grammars and themes the Crit CLI uses. Every line is commentable - in code files and inside the code blocks of a plan.",
      details: [
        "224 languages via Shiki — Go, Python, JavaScript, TypeScript, Rust, Ruby, Elixir, Java, C, C++, Shell, SQL, YAML, and many more.",
        "Each line of a code file, and each line inside a fenced code block, is a separate commentable element. Select line 3 and leave a review note right there.",
        "Pick any bundled theme for light and dark mode in Settings. The whole review page, not just the code, follows the theme you pick.",
        "Code preserves whitespace and formatting exactly as written. Long lines scroll or wrap, whichever you prefer."
      ],
      why_this_matters: [
        "AI agents frequently produce output that mixes prose and code — a plan document that includes shell commands, a spec that has SQL examples, a markdown file with embedded TypeScript snippets. When you're reviewing that output, you need the code to actually render as code, not as a wall of monospace text.",
        "Syntax highlighting makes errors visible. A wrong variable name or a mismatched bracket is much easier to spot when tokens are colored by role. When you're reviewing agent output for correctness, not just structure, that visual parsing matters.",
        "Per-line commenting inside code blocks is the part that's easy to overlook. Most markdown renderers highlight the block as a whole. Crit splits fenced code blocks into individual lines so you can select lines 4-7 inside a code block and leave a comment there, the same way you would on any other part of the document."
      ],
      how_crit_compares:
        "Standard markdown previewers (VS Code preview, Marked, etc.) render syntax highlighting but don't support comments. GitHub renders fenced code blocks with highlighting and allows PR comments at the file level, but you can't comment on a specific line inside a code block in a plain markdown file. Crit treats code blocks as first-class reviewable content."
    },
    "mermaid-diagrams" => %{
      title: "Mermaid Diagrams",
      tagline: "Rendered diagrams from fenced mermaid blocks",
      description:
        "Write mermaid syntax in a fenced code block and Crit renders it as an SVG diagram - flowcharts, sequence diagrams, state machines, and more.",
      details: [
        "Fenced blocks tagged with ```mermaid are automatically rendered as SVG diagrams in the browser. No extra tooling or plugins required.",
        "Supports flowcharts, sequence diagrams, class diagrams, state diagrams, Gantt charts, ER diagrams, and other mermaid diagram types.",
        "Diagrams scale to fit the available width without overflowing the layout.",
        "Standalone .mermaid and .mmd files open as rendered diagrams with a Diagram/Source toggle. Click a node, edge label or actor to comment on the line that defines it.",
        "You can still comment on mermaid blocks. Select the block's line range and leave feedback about the diagram's structure or content."
      ],
      why_this_matters: [
        "AI agents are capable of producing architecture diagrams, sequence flows, and state machines as Mermaid syntax if you ask them to. That's useful, but raw Mermaid text is hard to review. You can read it, but you can't quickly tell whether the flow makes sense until you see the rendered diagram.",
        "When Crit renders the diagram inline, you can review the visual output and the source simultaneously. If the sequence diagram shows the wrong order of events, you select the relevant lines in the source and leave a comment. The agent gets the comment with line numbers pointing to the exact Mermaid code that needs changing.",
        "This is particularly useful for architecture review at the planning stage. Before an agent writes any code, you can ask it to produce a diagram of the proposed approach, review it in Crit, leave comments, and let it revise before implementation starts. Catching structural issues in a diagram is faster than catching them in code."
      ],
      how_crit_compares:
        "Most markdown editors that support Mermaid (GitHub markdown preview, Notion, HackMD) render diagrams in preview mode, but they don't support inline comments on the source. Dedicated diagramming tools like Miro and draw.io don't accept Mermaid input and aren't designed for the write-review-revise loop with an AI agent."
    },
    "excalidraw" => %{
      title: "Excalidraw",
      tagline: "Hand-drawn diagrams and an infinite canvas, straight from the scene file",
      description:
        "Fenced excalidraw blocks and standalone .excalidraw files render as real Excalidraw drawings, in Excalidraw's own fonts and hand-drawn style. Open a scene with crit and you get an infinite canvas where every shape, arrow and label is commentable.",
      details: [
        "Fenced blocks tagged with ```excalidraw render as drawings in the browser. Standalone .excalidraw and .excalidraw.json files open with a Diagram/Source toggle.",
        "Click a shape, arrow or label in a rendered scene to comment on the exact JSON lines that define it.",
        "crit arch.excalidraw opens the scene as an infinite canvas - pan, zoom and grid included - with comments pinned to individual elements.",
        "Share the review and the person you send it to gets the same canvas in their browser. No Excalidraw account or export step needed.",
        "The raw JSON stays commentable too. Select the block's line range and leave feedback about the scene's structure or content."
      ],
      why_this_matters: [
        "Agents are increasingly asked to produce or edit architecture sketches and whiteboard-style diagrams, and Excalidraw is the common format for those. A raw .excalidraw file is JSON: impossible to review as a picture, painful to review as text.",
        "When Crit renders the scene, you review the drawing itself. If an arrow points at the wrong component, you click that arrow and say so. The comment lands on the JSON lines for that element, so the agent knows exactly what to change.",
        "On the canvas, comments pin to elements rather than lines, so a reviewer can walk the diagram spatially, the way you would point at a whiteboard, and the feedback stays attached to the right shape when the scene is shared."
      ],
      how_crit_compares:
        "Excalidraw's own editor renders scenes, but its comments live in a separate collaboration layer that an agent can't act on. Exported PNGs dropped into a doc lose the source entirely. Crit treats the .excalidraw file as reviewable source: the drawing, its JSON and the comments stay in one review."
    }
  }

  @modes_data %{
    "plans-docs" => %{
      label: "Plans & docs",
      screenshot: "plan",
      video: "https://assets.crit.md/plan-mode.mp4?v=20261015",
      poster: "https://assets.crit.md/plan-mode-poster.webp?v=20261015",
      eyebrow: "Mode · plans & docs",
      title: "Review the plan before the agent writes the code.",
      lead:
        "Pass crit a markdown file, a source file, or a docs page. It renders in the browser with the same inline-comment surface you'd use on a GitHub PR.",
      tags: [
        "Markdown render",
        "Syntax highlighting",
        "Code-fence ranges",
        "Mermaid diagrams",
        "Per-branch isolation"
      ],
      steps: [
        %{
          h: "Agent writes a plan",
          p:
            "Tell your agent to draft a plan or spec. Run <code class=\"font-bold text-(--crit-brand)\">/crit</code> on the resulting file — the agent waits for your review."
        },
        %{
          h: "Crit renders it",
          p:
            "Markdown rendered. Code fences syntax-highlighted. Mermaid diagrams drawn inline. Tables, lists, headings — all real."
        },
        %{
          h: "You comment",
          p:
            "Click a line number to comment. Drag to select a range. Insert a suggestion to show the agent the exact replacement you want."
        },
        %{
          h: "Hit Finish",
          p:
            "Comments are bundled into a structured prompt. Your agent picks them up, edits the file, and Crit reloads with a round-to-round diff."
        }
      ],
      features: [
        %{
          h: "Markdown that doesn't lie",
          p:
            "Headings, tables, lists, blockquotes — all rendered. No more reading raw markdown to figure out the structure."
        },
        %{
          h: "Round-to-round diff",
          p:
            "When the agent edits the file, Crit shows a split or unified diff. Your previous comments stay attached to the right lines so you can verify they were addressed."
        },
        %{
          h: "Suggestions, not paragraphs",
          p:
            "Select lines → Insert suggestion. The comment pre-fills with the original text. Edit to show the agent the exact replacement."
        },
        %{
          h: "Multiple files at once",
          p:
            "crit plan.md api-spec.md opens both in a single review. File tree on the left, comments per file, single Finish at the end."
        },
        %{
          h: "Mermaid diagrams render",
          p:
            "Architecture diagrams in mermaid blocks draw inline. Comment on the diagram source like any other block."
        },
        %{
          h: "Per-branch review state",
          p:
            "Switch git branches and Crit picks up where you left off on that branch. Review state lives outside your repo."
        }
      ]
    },
    "code" => %{
      label: "Code",
      screenshot: "diff",
      video: "https://assets.crit.md/diff-mode.mp4?v=20261015",
      poster: "https://assets.crit.md/diff-mode-poster.webp?v=20261015",
      eyebrow: "Mode · code",
      title: "Review the diff before you merge.",
      lead:
        "Point crit at a branch or PR. It auto-detects changed files, renders diffs with syntax highlighting, and lets you comment on any line — just like a PR review, but local and instant.",
      tags: [
        "Split / unified diff",
        "File tree",
        "Round-to-round diff",
        "PR sync"
      ],
      steps: [
        %{
          h: "Agent makes changes",
          p:
            "Your agent edits files across a branch. Run <code class=\"font-bold text-(--crit-brand)\">/crit</code> to review, or <code class=\"font-bold text-(--crit-brand)\">/crit --pr</code> to pick up the PR for the current branch (a number or URL works too)."
        },
        %{
          h: "Crit shows the diff",
          p:
            "Changed files in a tree with status badges and comment counts. Split or unified view. Colored additions and deletions."
        },
        %{
          h: "You comment on lines",
          p:
            "Same inline commenting as file mode — click, drag, type. Comments attach to specific diff lines."
        },
        %{
          h: "Hit Finish",
          p:
            "Structured feedback goes to the agent. It makes edits, and Crit shows what changed between rounds."
        }
      ],
      features: [
        %{
          h: "Auto file detection",
          p:
            "No arguments needed — crit detects changed files from your branch's diff against the base."
        },
        %{
          h: "Split and unified views",
          p:
            "Toggle between side-by-side and inline diff with one click. Preference persists across rounds."
        },
        %{
          h: "Round-to-round diff",
          p:
            "See exactly what your agent changed between review rounds. Previous comments stay visible on the updated lines."
        },
        %{
          h: "PR sync",
          p:
            "crit push sends local comments to a GitHub PR. crit pull fetches PR comments back. Add --viewed either way to sync the files you have ticked as reviewed. Review locally, sync when ready."
        },
        %{
          h: "File tree with status",
          p:
            "Added, modified, deleted — color-coded badges. Comment counts per file so you know what's been reviewed."
        },
        %{
          h: "Expandable context",
          p:
            "Collapsed unchanged lines expand on click. See the full file without leaving the diff view."
        }
      ]
    },
    "story" => %{
      label: "Story",
      screenshot: nil,
      # Served from Cloudflare R2 (assets.crit.md)
      video: "https://assets.crit.md/story-mode.mp4?v=20261015",
      poster: "https://assets.crit.md/story-mode-poster.webp?v=20261015",
      eyebrow: "Mode · story",
      title: "Let the agent walk you through the diff.",
      lead:
        "Organize the diff around themes that belong together — not chronological file order — so the important work surfaces first. Crit opens a chaptered narrative overview so you understand what happened before you dig into lines.",
      tags: [
        "Chaptered overview",
        "Branch / PR / MR / range",
        "Diff toggle"
      ],
      steps: [
        %{
          h: "Ask for a story",
          p:
            "After <code class=\"font-bold text-(--crit-brand)\">crit install &lt;tool&gt;</code>, run <code class=\"font-bold text-(--crit-brand)\">/crit-story</code> on a branch, PR, MR, or range."
        },
        %{
          h: "Agent authors chapters",
          p:
            "The agent groups the diff into a prologue and thematic chapters, with a dedicated support bucket for incidental noise — formatting, lockfiles, generated files."
        },
        %{
          h: "Crit opens the story rail",
          p:
            "Each chapter renders as its own section with commentary and the relevant excerpts — a narrative, not a raw diff dump."
        },
        %{
          h: "You review and comment",
          p:
            "Read chapter by chapter to understand intent, and leave line comments as you go — comments work in story mode. Toggle to Diff when you want the raw hunks."
        }
      ],
      features: [
        %{
          h: "Thematic chapters",
          p:
            "The diff is grouped by intent, not by file path. A feature, a refactor, and a bugfix in the same branch become three separate chapters."
        },
        %{
          h: "Prologue sets the scene",
          p:
            "A short prologue chapter states what the branch is trying to do before you read a single hunk."
        },
        %{
          h: "Support bucket for noise",
          p:
            "Formatting-only changes, lockfile bumps, and generated files land in a dedicated support bucket instead of cluttering the narrative chapters."
        },
        %{
          h: "Works for branch, PR, MR, or range",
          p:
            "Point it at a local branch, a GitHub PR, a GitLab MR, or an arbitrary commit range — the story is built from the diff, not the hosting platform."
        }
      ],
      cost: %{
        title: "Token cost.",
        lead:
          "Generating a story is LLM-driven exploration: your agent reads the diff prep, may open related source, and writes the chapters. That spend is on your agent's model — Crit does not bill for stories. Cost tracks how complex and multi-theme the change is (and how much the model explores), not a simple file or line count. It does not scale linearly with diff size. In our experience, complex PRs (~20–50 files, ~2k–5k lines changed) cost about $1–$1.40 with Claude Opus 5 via /crit-story.",
        rows: [
          %{
            size: "Mid-size",
            detail: "~10 files, hundreds of lines — one or two themes.",
            indication: "Often around ~$0.40"
          },
          %{
            size: "Large",
            detail: "~20 files, ~2k lines changed — multi-theme.",
            indication: "Often around ~$1–$1.40"
          },
          %{
            size: "Very large",
            detail: "~50 files, ~5k lines changed — many hunks.",
            indication: "Still often ~$1–$1.40; exploration depth matters more than raw size"
          }
        ],
        footnote:
          "Measured as in-session /crit-story with Claude Opus 5. Session/project context (agent docs, skills, tools) is a separate baseline on top of story work."
      }
    },
    "live" => %{
      label: "Live",
      screenshot: "live",
      video: "https://assets.crit.md/live-mode.mp4?v=20261015",
      poster: "https://assets.crit.md/live-mode-poster.webp?v=20261015",
      eyebrow: "Mode · live",
      title: "Leave comments on the app, not in the chat.",
      lead:
        "Crit reverse-proxies your dev server into an iframe. Click any DOM element to pin a comment to it. Your agent reads the feedback and iterates — the page reloads live.",
      tags: [
        "Click-to-pin DOM",
        "Selector anchoring",
        "Live reload"
      ],
      steps: [
        %{
          h: "Agent builds a page",
          p:
            "Your agent writes frontend code and starts a dev server. /crit launches crit in live mode pointed at localhost."
        },
        %{
          h: "Crit proxies the page",
          p:
            "Your running app appears inside Crit's review surface. It's the real page — interactive, scrollable, live."
        },
        %{
          h: "You click elements to comment",
          p:
            "Click any DOM element to pin a comment. Crit anchors it by CSS selector so it survives minor layout changes."
        },
        %{
          h: "Hit Finish",
          p:
            "The agent gets element-specific feedback. It edits the code, the dev server reloads, and you review the updated page."
        }
      ],
      features: [
        %{
          h: "Click-to-pin DOM",
          p:
            "Click any element in the page to start a comment. Crit highlights the element and generates a stable CSS selector as the anchor."
        },
        %{
          h: "Selector anchoring",
          p:
            "Comments are anchored by CSS selector, not coordinates. Minor layout shifts don't break your feedback."
        },
        %{
          h: "Works with any dev server",
          p:
            "Vite, Next.js, Phoenix, Rails — anything serving HTTP on localhost. Crit proxies it transparently."
        },
        %{
          h: "No browser extension needed",
          p:
            "Pure reverse proxy approach. No extension to install — Crit injects its script through the proxy so your app code stays untouched."
        }
      ]
    },
    "preview" => %{
      label: "Preview",
      screenshot: "preview",
      video: "https://assets.crit.md/preview-mode.mp4?v=20261015",
      poster: "https://assets.crit.md/preview-mode-poster.webp?v=20261015",
      eyebrow: "Mode · preview",
      title: "Review the HTML your agent generated.",
      lead:
        "Your agent produced a landing page, a dashboard, or a mockup as a static HTML file. Crit renders it in a browser and lets you click any element to leave a comment — no dev server, no build step.",
      tags: [
        "Static HTML iframe",
        "Click-to-comment",
        "Asset siblings served",
        "No dev server"
      ],
      steps: [
        %{
          h: "Agent generates HTML",
          p:
            "Your agent produces an HTML file — a landing page, a dashboard, a mockup. Run crit on the file to open it in preview mode."
        },
        %{
          h: "Crit renders the file",
          p:
            "The HTML renders in an iframe with sibling assets (CSS, images, JS) served from the same directory. It looks exactly as intended."
        },
        %{
          h: "You click elements to comment",
          p:
            "Click any element in the page to pin a comment to it. Crit anchors it by CSS selector so it survives when the agent regenerates the file."
        },
        %{
          h: "Hit Finish",
          p:
            "The agent gets element-specific feedback, regenerates the file, and Crit reloads with the updated preview."
        }
      ],
      features: [
        %{
          h: "Rendered, not raw",
          p:
            "The HTML file renders in an iframe — you see the page as a user would, not the source code. Crit serves sibling CSS, images, and JS automatically."
        },
        %{
          h: "Click any element to comment",
          p:
            "Click a button, a heading, an image — Crit highlights it and anchors your comment by CSS selector. Minor layout changes don't break your feedback."
        },
        %{
          h: "No server, no build step",
          p:
            "Point crit at an HTML file and it works. No dev server to start, no dependencies to install, no build pipeline."
        },
        %{
          h: "Works with any HTML artifact",
          p:
            "Landing pages, email templates, generated dashboards, design mockups — anything self-contained as HTML."
        }
      ]
    }
  }

  @feature_order ~w(inline-comments split-unified-diff ai-review-loop vim-keybindings share-reviews syntax-highlighting mermaid-diagrams excalidraw)

  @faq [
    %{
      q: "What is Crit?",
      a:
        "An open-source review surface for AI coding agents. Your agent writes a plan or a diff, Crit renders it in the browser like a pull request, and you comment on the exact lines you want changed. The agent reads your comments and revises. It runs locally and nothing leaves your machine unless you click Share."
    },
    %{
      q: "Why this over just asking the agent to review?",
      a:
        "Because the agent reviewing its own output is the thing you're trying to escape. Crit puts you back in the loop. You see the lines, you point at them, the agent responds to specific feedback — not your fuzzy recollection of what you wanted."
    },
    %{
      q: "Why this over a /review slash command?",
      a:
        "Slash commands review once and dump prose. Crit gives you a persistent surface: comments stay attached to lines across rounds, round-to-round diffs show what actually changed, and unresolved threads stay unresolved until you say so."
    },
    %{
      q: "Why a browser at all? I'm already in the terminal.",
      a:
        "Because line-precise feedback on a 600-line plan is miserable in a terminal. Markdown rendering. Syntax highlighting. Click-and-drag selection. Same shape as a GitHub PR, no GitHub round-trip."
    },
    %{
      q: "Why not just write a better prompt up front?",
      a:
        "You will. You'll still want to push back on the result. The first prompt rarely lands; the second one — informed by what the agent actually produced — usually does."
    },
    %{
      q: "Does anything leave my machine?",
      a:
        "No, unless you click Share. Server binds to 127.0.0.1. Zero telemetry. Sharing uploads explicitly, to crit.md or your own self-hosted crit-web."
    },
    %{
      q: "Does it work with my agent?",
      a:
        "If your agent can read a file and execute a shell command, yes. Crit ships first-class plugins for Claude Code, Cursor, Copilot, Codex, OpenCode, Gemini, Qwen, Hermes, Pi, OMO, omp, Grok, Amp, Windsurf, Cline and Aider."
    }
  ]

  @testimonials [
    %{
      highlight: "A clean local UI to batch my feedback and iterate.",
      body: [
        "Crit saves me so much time reviewing Claude Code plans - instead of fumbling with line numbers or accidental sends, I get a clean local UI to batch my feedback and iterate, all without leaving my workflow."
      ],
      author: "Omer",
      role: "Principal Engineer",
      link: "https://x.com/omervk",
      avatar: "/images/testimonials/omervk.jpg"
    },
    %{
      highlight: "Review and iterate on plans, down to specific sections.",
      body: [
        "I use Crit daily to tighten feedback loops with my coding agent. Being able to review and iterate on plans, down to specific sections, or entire spec folders has made AI-assisted development feel fast and controlled.",
        "The integration into my Claude Code setup is seamless and just clicks."
      ],
      author: "Ullrich Schäfer",
      role: "Engineering Manager @ Pitch",
      link: "https://www.linkedin.com/in/ullrichschaefer/",
      avatar: "/images/testimonials/ullrichschaefer.jpg"
    },
    %{
      highlight: "It's like a pull request review but for your plan.",
      body: [
        "I've been using crit to review plans for some times. I use claude code in the command line without an IDE, so being to quickly check the plan with rendering is super nice.",
        "The system allowing you to add comments is the killer feature: it's like a pull request review but for your plan.",
        "On long, complex plans I used to ask Claude things like \"on point 3., we should do X, drop point 7., ...\". Using comments makes it more straightforward and easy to review later."
      ],
      author: "Vincent",
      role: "Senior Software Engineer",
      link: "https://x.com/vineus",
      avatar: "/images/testimonials/vineus.jpg"
    },
    %{
      highlight: "Genuinely game changing for agentic workflows.",
      body: [
        "Crit feels genuinely game changing for agentic workflows. It just works.",
        "It fits into my setup with basically zero friction, and makes reviewing plans feel fast, natural, and way less annoying than pushing code to GitHub just to leave feedback. It's so easy to use I use it to give feedback to my agents every iteration of the process.",
        "The collaborative features are still a little early, but they're already kind of amazing. This is the tool that makes me surprised that the major AI labs aren't building this into their harnesses themselves."
      ],
      author: "@vereisyaps",
      role: "Tech Lead",
      link: "https://x.com/vereisyaps",
      avatar: "/images/testimonials/vereisyaps.png"
    }
  ]

  def home(conn, _params) do
    if Application.get_env(:crit, :selfhosted) do
      redirect(conn, to: "/overview")
    else
      render(conn, :home,
        latest_newsletter: List.first(Crit.Newsletters.list()),
        newsletter_form:
          Phoenix.Component.to_form(Crit.Newsletters.change_subscription(), as: :newsletter),
        demo_token: Application.get_env(:crit, :demo_review_token),
        recent_articles: Crit.Articles.recent(),
        testimonials: @testimonials,
        faq: @faq,
        canonical_url: canonical_url(conn),
        page_title: "Crit - Review AI agent plans and code diffs in your browser",
        meta_description:
          "Review AI coding agents' plans, diffs and running apps in the browser. Inline comments, round-by-round diffs. Local-first, works with any agent.",
        json_ld: %{
          "@context" => "https://schema.org",
          "@type" => "SoftwareApplication",
          "name" => "Crit",
          "applicationCategory" => "DeveloperApplication",
          "operatingSystem" => "macOS, Linux, Windows",
          "description" =>
            "Review AI coding agents' plans, diffs and running apps in the browser. Local-first, works with any agent.",
          "url" => "https://crit.md",
          "offers" => %{
            "@type" => "Offer",
            "price" => "0",
            "priceCurrency" => "USD"
          }
        }
      )
    end
  end

  def features(conn, _params) do
    render(conn, :features,
      feature_order: @feature_order,
      features: @features,
      canonical_url: canonical_url(conn),
      page_title: "Features - Crit",
      meta_description:
        "Inline comments, multi-round diffs, git diff viewer, vim keybindings, shared reviews, syntax highlighting, and more. Built for the feedback loop between you and your agent."
    )
  end

  def feature(conn, %{"slug" => slug}) do
    case Map.fetch(@features, slug) do
      {:ok, feature} ->
        render(conn, :feature,
          feature: feature,
          slug: slug,
          demo_token: Application.get_env(:crit, :demo_review_token),
          feature_order: @feature_order,
          features: @features,
          canonical_url: canonical_url(conn),
          page_title: "#{feature.title} - Crit",
          meta_description: "#{feature.tagline}. #{feature.description}",
          json_ld: %{
            "@context" => "https://schema.org",
            "@type" => "BreadcrumbList",
            "itemListElement" => [
              %{
                "@type" => "ListItem",
                "position" => 1,
                "name" => "Home",
                "item" => "https://crit.md/"
              },
              %{
                "@type" => "ListItem",
                "position" => 2,
                "name" => "Features",
                "item" => "https://crit.md/features"
              },
              %{
                "@type" => "ListItem",
                "position" => 3,
                "name" => feature.title,
                "item" => "https://crit.md/features/#{slug}"
              }
            ]
          }
        )

      :error ->
        conn
        |> put_status(:not_found)
        |> put_view(CritWeb.ErrorHTML)
        |> render(:"404")
    end
  end

  def build_integration(conn, _params) do
    render(conn, :build_integration,
      canonical_url: canonical_url(conn),
      page_title: "Build Your Own Integration - Crit",
      meta_description:
        "Create a Crit integration for any AI coding agent. Learn the protocol, file format, and slash command patterns.",
      json_ld: %{
        "@context" => "https://schema.org",
        "@type" => "BreadcrumbList",
        "itemListElement" => [
          %{
            "@type" => "ListItem",
            "position" => 1,
            "name" => "Home",
            "item" => "https://crit.md/"
          },
          %{
            "@type" => "ListItem",
            "position" => 2,
            "name" => "Integrations",
            "item" => "https://crit.md/integrations"
          },
          %{
            "@type" => "ListItem",
            "position" => 3,
            "name" => "Build Your Own",
            "item" => "https://crit.md/integrations/build-your-own"
          }
        ]
      }
    )
  end

  def integrations(conn, _params) do
    render(conn, :integrations,
      canonical_url: canonical_url(conn),
      page_title: "Integrations - Crit",
      meta_description:
        "Set up Crit with Claude Code, Cursor, GitHub Copilot, Windsurf, Aider, or Cline. Drop-in config files for each agent.",
      json_ld: %{
        "@context" => "https://schema.org",
        "@type" => "BreadcrumbList",
        "itemListElement" => [
          %{
            "@type" => "ListItem",
            "position" => 1,
            "name" => "Home",
            "item" => "https://crit.md/"
          },
          %{
            "@type" => "ListItem",
            "position" => 2,
            "name" => "Integrations",
            "item" => "https://crit.md/integrations"
          }
        ]
      }
    )
  end

  def integration(conn, %{"tool" => tool_id}) do
    case Crit.Integrations.get_tool(tool_id) do
      {:ok, tool} ->
        render(conn, :integration,
          tool: tool,
          canonical_url: canonical_url(conn),
          page_title: tool.page_title,
          meta_description: tool.meta,
          json_ld: %{
            "@context" => "https://schema.org",
            "@type" => "BreadcrumbList",
            "itemListElement" => [
              %{
                "@type" => "ListItem",
                "position" => 1,
                "name" => "Home",
                "item" => "https://crit.md/"
              },
              %{
                "@type" => "ListItem",
                "position" => 2,
                "name" => "Integrations",
                "item" => "https://crit.md/integrations"
              },
              %{
                "@type" => "ListItem",
                "position" => 3,
                "name" => tool.name,
                "item" => "https://crit.md/integrations/#{tool_id}"
              }
            ]
          }
        )

      :error ->
        conn
        |> put_status(:not_found)
        |> put_view(html: CritWeb.ErrorHTML)
        |> render(:"404")
    end
  end

  def terms(conn, _params) do
    render(conn, :terms,
      canonical_url: canonical_url(conn),
      page_title: "Terms of Service - Crit",
      meta_description:
        "Terms of service for Crit, the markdown review tool for AI coding agents."
    )
  end

  def privacy(conn, _params) do
    render(conn, :privacy,
      canonical_url: canonical_url(conn),
      page_title: "Privacy Policy - Crit",
      meta_description:
        "Privacy policy for Crit. Local-first by default - your files never leave your machine unless you explicitly share."
    )
  end

  def self_hosting(conn, _params) do
    render(conn, :self_hosting,
      canonical_url: canonical_url(conn),
      page_title: "Self-Hosting - Crit",
      meta_description:
        "Run your own instance of Crit Web with Docker. Full guide with docker-compose, environment variables, and setup instructions."
    )
  end

  def getting_started(conn, _params) do
    render(conn, :getting_started,
      canonical_url: canonical_url(conn),
      page_title: "Getting Started - Crit",
      meta_description:
        "Install Crit and run your first review in under a minute. Single binary, zero dependencies. Works with Claude Code, Cursor, GitHub Copilot, and any AI coding agent."
    )
  end

  def mode(conn, %{"mode" => slug}) do
    case Map.fetch(@modes_data, slug) do
      {:ok, mode} ->
        render(conn, :mode,
          mode: mode,
          canonical_url: canonical_url(conn),
          page_title: "#{mode.label} Mode - Crit",
          meta_description: mode.lead,
          og_image:
            if(mode.screenshot,
              do: "https://crit.md/images/screenshots/#{mode.screenshot}-dark@2x.png",
              else: "https://crit.md/images/og.png"
            ),
          json_ld: %{
            "@context" => "https://schema.org",
            "@type" => "BreadcrumbList",
            "itemListElement" => [
              %{
                "@type" => "ListItem",
                "position" => 1,
                "name" => "Home",
                "item" => "https://crit.md/"
              },
              %{
                "@type" => "ListItem",
                "position" => 2,
                "name" => "#{mode.label} Mode",
                "item" => "https://crit.md/modes/#{slug}"
              }
            ]
          }
        )

      :error ->
        conn
        |> put_status(:not_found)
        |> put_view(CritWeb.ErrorHTML)
        |> render(:"404")
    end
  end

  def articles(conn, _params) do
    case Crit.Articles.list() do
      [] ->
        conn
        |> put_status(:not_found)
        |> put_view(CritWeb.ErrorHTML)
        |> render(:"404")

      [featured | rest] ->
        render(conn, :articles,
          featured: featured,
          rest: rest,
          canonical_url: canonical_url(conn),
          page_title: "Articles - Crit",
          meta_description:
            "Essays on reviewing AI agent output, structured feedback loops, and shipping with more control."
        )
    end
  end

  def article(conn, %{"slug" => slug}) do
    case Crit.Articles.get(slug) do
      nil ->
        conn
        |> put_status(:not_found)
        |> put_view(CritWeb.ErrorHTML)
        |> render(:"404")

      article ->
        render(conn, :article,
          article: article,
          canonical_url: canonical_url(conn),
          page_title: "#{article.title} - Crit",
          meta_description: article.excerpt,
          og_image: article.hero_image,
          json_ld: %{
            "@context" => "https://schema.org",
            "@type" => "Article",
            "headline" => article.title,
            "description" => article.excerpt,
            "datePublished" => Crit.Articles.format_date_iso(article.published_at),
            "author" => %{
              "@type" => "Person",
              "name" => article.author
            },
            "image" => article.hero_image,
            "publisher" => %{
              "@type" => "Organization",
              "name" => "Crit",
              "url" => "https://crit.md"
            }
          }
        )
    end
  end

  def changelog(conn, _params) do
    releases = Crit.Changelog.list_releases()
    cli_releases = Enum.filter(releases, &(&1.source == :cli))
    web_releases = Enum.filter(releases, &(&1.source == :web))

    render(conn, :changelog,
      cli_releases: cli_releases,
      web_releases: web_releases,
      canonical_url: canonical_url(conn),
      page_title: "Changelog - Crit",
      meta_description: "What's new in Crit. Release notes for the Crit CLI and crit.md."
    )
  end

  defp canonical_url(conn) do
    "#{CritWeb.Endpoint.url()}#{conn.request_path}"
  end

  @sitemap_paths [
    {"/", "weekly", "1.0"},
    {"/features", "weekly", "0.9"},
    {"/features/inline-comments", "monthly", "0.8"},
    {"/features/split-unified-diff", "monthly", "0.8"},
    {"/features/ai-review-loop", "monthly", "0.8"},
    {"/features/vim-keybindings", "monthly", "0.8"},
    {"/features/share-reviews", "monthly", "0.8"},
    {"/features/syntax-highlighting", "monthly", "0.8"},
    {"/features/mermaid-diagrams", "monthly", "0.8"},
    {"/features/excalidraw", "monthly", "0.8"},
    {"/integrations", "monthly", "0.8"},
    {"/integrations/claude-code", "monthly", "0.8"},
    {"/integrations/cursor", "monthly", "0.8"},
    {"/integrations/github-copilot", "monthly", "0.8"},
    {"/integrations/opencode", "monthly", "0.8"},
    {"/integrations/codex", "monthly", "0.8"},
    {"/integrations/gemini", "monthly", "0.8"},
    {"/integrations/qwen", "monthly", "0.8"},
    {"/integrations/hermes", "monthly", "0.8"},
    {"/integrations/pi", "monthly", "0.8"},
    {"/integrations/omo", "monthly", "0.8"},
    {"/integrations/omp", "monthly", "0.8"},
    {"/integrations/grok", "monthly", "0.8"},
    {"/integrations/ampcode", "monthly", "0.8"},
    {"/integrations/windsurf", "monthly", "0.8"},
    {"/integrations/cline", "monthly", "0.8"},
    {"/integrations/aider", "monthly", "0.8"},
    {"/integrations/build-your-own", "monthly", "0.7"},
    {"/modes/plans-docs", "monthly", "0.8"},
    {"/modes/code", "monthly", "0.8"},
    {"/modes/story", "monthly", "0.8"},
    {"/modes/live", "monthly", "0.8"},
    {"/modes/preview", "monthly", "0.8"},
    {"/getting-started", "monthly", "0.9"},
    {"/self-hosting", "monthly", "0.7"},
    {"/articles", "weekly", "0.8"},
    {"/newsletter", "monthly", "0.5"},
    {"/changelog", "daily", "0.7"},
    {"/terms", "monthly", "0.3"},
    {"/privacy", "monthly", "0.3"}
  ]

  def robots_txt(conn, _params) do
    body =
      if Application.get_env(:crit, :selfhosted, false) do
        """
        User-agent: *
        Disallow: /
        """
      else
        """
        User-agent: *
        Allow: /
        Disallow: /api/
        Disallow: /dashboard
        Disallow: /set-name
        Disallow: /auth/

        Sitemap: #{CritWeb.Endpoint.url()}/sitemap.xml
        """
      end

    conn
    |> put_resp_content_type("text/plain")
    |> send_resp(200, body)
  end

  def sitemap_xml(conn, _params) do
    # Self-hosted copies must not advertise URLs: an empty urlset keeps
    # crawlers from discovering the copy's pages (robots.txt already
    # disallows everything and omits the Sitemap directive there).
    body =
      if Application.get_env(:crit, :selfhosted, false) do
        """
        <?xml version="1.0" encoding="UTF-8"?>
        <urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9">
        </urlset>
        """
      else
        base = CritWeb.Endpoint.url()

        static_entries =
          Enum.map(@sitemap_paths, fn {p, f, pr} -> sitemap_entry(base <> p, f, pr) end)

        article_entries =
          Crit.Articles.list()
          |> Enum.map(fn article ->
            sitemap_entry(base <> "/articles/#{article.slug}", "monthly", "0.6")
          end)

        newsletter_entries =
          Enum.map(Crit.Newsletters.list(), fn newsletter ->
            sitemap_entry(base <> "/newsletter/#{newsletter.slug}", "yearly", "0.4")
          end)

        review_entries =
          Crit.Reviews.list_public_review_tokens()
          |> Enum.map(fn token -> sitemap_entry(base <> "/r/#{token}", "weekly", "0.5") end)

        """
        <?xml version="1.0" encoding="UTF-8"?>
        <urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9">
        #{Enum.join(static_entries ++ article_entries ++ newsletter_entries ++ review_entries, "\n")}
        </urlset>
        """
      end

    conn
    |> put_resp_content_type("application/xml")
    |> send_resp(200, body)
  end

  defp sitemap_entry(url, freq, priority) do
    """
      <url>
        <loc>#{url}</loc>
        <changefreq>#{freq}</changefreq>
        <priority>#{priority}</priority>
      </url>\
    """
  end
end
