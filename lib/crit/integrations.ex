defmodule Crit.Integrations do
  @moduledoc """
  Static integration metadata for the /integrations pages.

  Lists supported AI coding agents (Claude Code, Cursor, Copilot, etc.) and
  the reusable component descriptions referenced from each tool's page.
  """

  @tools [
    %{
      id: "claude-code",
      name: "Claude Code",
      tagline: "The full Crit workflow for Claude Code",
      logo: %{
        light: "/images/integrations/claude-code-light.svg",
        dark: "/images/integrations/claude-code-dark.svg"
      },
      page_title: "Crit + Claude Code - plan-mode review for AI agents",
      meta:
        "Install crit's plugin for Claude Code: a /crit slash command, the crit-cli skill, and an automatic plan-mode review hook that opens every plan for inline review before any code is written.",
      intro:
        "Claude Code is the only agent with the plan-mode hook: every plan it writes goes through Crit for inline review before any file edits happen.",
      command: "crit install claude-code",
      components: [:crit_command, :crit_cli_skill, :plan_hook],
      marketplace: %{
        intro:
          "Installs a global Claude Code plugin with the /crit slash command, the crit-cli skill, and the plan-mode hook below. Works across every project.",
        commands: [
          "claude plugin marketplace add tomasz-tomczyk/crit",
          "claude plugin install crit@crit"
        ]
      }
    },
    %{
      id: "cursor",
      name: "Cursor",
      tagline: "Inline review for Cursor",
      logo: %{
        light: "/images/integrations/cursor-light.svg",
        dark: "/images/integrations/cursor-dark.svg"
      },
      page_title: "Crit + Cursor - inline review for plans and code",
      meta:
        "Install crit for Cursor: drops a /crit slash command and the crit-cli skill into .cursor/skills/. Cursor auto-loads them so the agent reviews plans with you before writing code.",
      intro:
        "crit installs the /crit command and the crit-cli helper into .cursor/skills/. Cursor auto-loads them, no extra setup.",
      command: "crit install cursor",
      components: [:crit_command, :crit_cli_skill]
    },
    %{
      id: "github-copilot",
      name: "GitHub Copilot",
      tagline: "Crit as a Copilot Agent Skill",
      logo: %{
        light: "/images/integrations/github-copilot-light.svg",
        dark: "/images/integrations/github-copilot-dark.svg"
      },
      page_title: "Crit + GitHub Copilot - review AI plans inline",
      meta:
        "Install crit as a GitHub Copilot Agent Skill. Drops .github/skills/crit/SKILL.md and .github/skills/crit-cli/SKILL.md so Copilot auto-loads the review workflow.",
      intro:
        "Copilot auto-discovers Agent Skills under .github/skills/ in your repo, or under ~/.agents/skills/ for a global install.",
      command: "crit install github-copilot",
      components: [:crit_command, :crit_cli_skill]
    },
    %{
      id: "opencode",
      name: "OpenCode",
      tagline: "Crit as an OpenCode skill",
      logo: %{
        light: "/images/integrations/opencode-light.svg",
        dark: "/images/integrations/opencode-dark.svg"
      },
      page_title: "Crit + OpenCode - inline plan review",
      meta:
        "Install crit's OpenCode skill. Drops .opencode/skills/crit/SKILL.md so OpenCode auto-activates the review workflow when you ask it to plan or review changes.",
      intro:
        "OpenCode discovers skills from .opencode/skills/ based on their frontmatter. The crit skill triggers on plan and review requests.",
      command: "crit install opencode",
      components: [:crit_command, :crit_cli_skill]
    },
    %{
      id: "codex",
      name: "Codex",
      tagline: "The full Crit workflow for Codex",
      logo: %{
        light: "/images/integrations/codex-light.svg",
        dark: "/images/integrations/codex-dark.svg"
      },
      page_title: "Crit + OpenAI Codex CLI - plan-mode review for AI agents",
      meta:
        "Install crit's Codex plugin: a $crit skill, the crit-cli skill, and a proposed-plan Stop hook that opens every in-chat plan for inline review before the turn ends.",
      intro:
        "Codex is the only agent besides Claude Code with a plan hook: proposed plans in Plan mode go through Crit for inline review before the turn completes. Install the plugin for the hook; skills-only install works for on-demand $crit on files already on disk.",
      command: "crit install codex",
      components: [:codex_crit_command, :crit_cli_skill, :codex_plan_hook],
      marketplace: %{
        intro:
          "Installs the Crit Codex plugin globally: $crit and crit-cli skills, a local marketplace entry, and the proposed-plan Stop hook. Enables the plugin in ~/.codex/config.toml automatically.",
        commands: [
          "cd ~ && crit install codex-plugin"
        ]
      },
      per_project_note:
        "Run from the project root for skills only - $crit and crit-cli land in .agents/skills/. No plan hook. For the hook too, run crit install codex-plugin instead and commit plugins/crit/."
    },
    %{
      id: "gemini",
      name: "Gemini CLI",
      tagline: "Crit as a Gemini CLI skill",
      logo: %{
        light: "/images/integrations/gemini-light.svg",
        dark: "/images/integrations/gemini-dark.svg"
      },
      page_title: "Crit + Gemini CLI - review AI plans inline",
      meta:
        "Install crit's Gemini CLI integration. Drops a /crit slash command, the crit-cli skill, and merges an exit_plan_mode hook into .gemini/settings.json so Gemini routes every plan through Crit for inline review.",
      intro:
        "Gemini CLI auto-loads commands and skills from .gemini/ (project) and ~/.gemini/ (global). crit installs the /crit command, the crit-cli skill, and an exit_plan_mode hook that hands every plan to Crit before any code is written.",
      command: "crit install gemini",
      components: [:crit_command, :crit_cli_skill]
    },
    %{
      id: "antigravity",
      name: "Antigravity",
      tagline: "Crit as a Google Antigravity skill",
      logo: nil,
      page_title: "Crit + Antigravity - review AI plans inline",
      meta:
        "Install crit's Antigravity integration. Drops the crit, crit-cli and crit-story skills into .agents/skills/ (project) or ~/.gemini/config/skills/ (global) so you can start a review with /crit.",
      intro:
        "Antigravity discovers skills from .agents/skills/ in a project and from ~/.gemini/config/skills/ globally. Run `crit install antigravity` for project skills, or `cd ~ && crit install antigravity` for global ones. Invoke /crit to start a review loop, or /crit-story to author a story and review it.",
      command: "crit install antigravity",
      components: [:crit_command, :crit_cli_skill]
    },
    %{
      id: "qwen",
      name: "Qwen Code",
      tagline: "Crit as a Qwen Code skill",
      logo: %{
        light: "/images/integrations/qwen-light.svg",
        dark: "/images/integrations/qwen-dark.svg"
      },
      page_title: "Crit + Qwen Code - review AI plans inline",
      meta:
        "Install crit's Qwen Code skill. Drops .qwen/skills/crit/ and .qwen/skills/crit-cli/ so Qwen Code auto-loads the review workflow.",
      intro:
        "Qwen Code auto-discovers skills from .qwen/skills/ (project) and ~/.qwen/skills/ (global). The crit skill activates whenever Qwen plans or reviews code.",
      command: "crit install qwen",
      components: [:crit_command, :crit_cli_skill]
    },
    %{
      id: "hermes",
      name: "Hermes",
      tagline: "Crit as a Hermes skill",
      logo: nil,
      page_title: "Crit + Hermes - review AI plans inline",
      meta:
        "Install crit's Hermes integration. A global install (`cd ~ && crit install hermes`) drops skills into ~/.hermes/skills/ where Hermes auto-discovers them across every project.",
      intro:
        "Hermes auto-discovers skills from ~/.hermes/skills/. Run `crit install hermes` from your home directory for the recommended global setup, or install per-project and add `.hermes/skills` to `external_dirs` under the `skills` section of ~/.hermes/config.yaml.",
      command: "crit install hermes",
      components: [:crit_command, :crit_cli_skill]
    },
    %{
      id: "pi",
      name: "Pi",
      tagline: "Crit as a Pi skill",
      logo: %{
        light: "/images/integrations/pi-light.svg",
        dark: "/images/integrations/pi-dark.svg"
      },
      page_title: "Crit + Pi - review AI plans inline",
      meta:
        "Install crit's Pi integration. Drops skills into .pi/skills/ (project) or ~/.pi/agent/skills/ (global) so Pi auto-discovers the review workflow.",
      intro:
        "Pi auto-discovers skills from .pi/skills/ (project) and ~/.pi/agent/skills/ (global). The global path differs from the project path, and `crit install pi` handles both cases automatically.",
      command: "crit install pi",
      components: [:crit_command, :crit_cli_skill]
    },
    %{
      id: "omo",
      name: "OMO",
      tagline: "Crit as an OMO skill",
      logo: %{
        light: "/images/integrations/omo-light.svg",
        dark: "/images/integrations/omo-dark.svg"
      },
      page_title: "Crit + OMO - review AI plans inline",
      meta:
        "Install crit's OMO integration. Drops skills into .omo/skills/ (project) or ~/.omo/agent/skills/ (global) so OMO can start a review loop with /skill:crit.",
      intro:
        "OMO reads skills from .omo/skills/ (project) and ~/.omo/agent/skills/ (global). Run `crit install omo` for project skills, or `cd ~ && crit install omo` for global ones. Invoke /skill:crit to start a review loop or /skill:crit-story to write a story and review it. Project-local skills need OMO's project trust.",
      command: "crit install omo",
      components: [:crit_command, :crit_cli_skill]
    },
    %{
      id: "omp",
      name: "omp (Oh My Pi)",
      tagline: "Crit as an omp skill",
      logo: %{
        light: "/images/integrations/omp-light.svg",
        dark: "/images/integrations/omp-dark.svg"
      },
      page_title: "Crit + omp - review AI plans inline",
      meta:
        "Install crit's omp (Oh My Pi) integration. Drops skills into .omp/skills/ (project) or ~/.omp/agent/skills/ (global) so omp can start a review loop with /skill:crit.",
      intro:
        "omp reads skills from .omp/skills/ (project) and ~/.omp/agent/skills/ (global). Run `crit install omp` for project skills, or `cd ~ && crit install omp` for global ones, then restart omp so it picks them up. Invoke /skill:crit to start a review loop or /skill:crit-story to write a story and review it.",
      command: "crit install omp",
      components: [:crit_command, :crit_cli_skill]
    },
    %{
      id: "grok",
      name: "Grok",
      tagline: "Crit as a Grok skill",
      logo: %{
        light: "/images/integrations/grok-light.svg",
        dark: "/images/integrations/grok-dark.svg"
      },
      page_title: "Crit + Grok - review AI plans inline",
      meta:
        "Install crit's Grok skill. Drops .grok/skills/crit/ and .grok/skills/crit-cli/ so Grok auto-loads the review workflow.",
      intro:
        "Grok auto-discovers skills from .grok/skills/ (project) and ~/.grok/skills/ (global). The crit skill activates whenever Grok plans or reviews code.",
      command: "crit install grok",
      components: [:crit_command, :crit_cli_skill]
    },
    %{
      id: "ampcode",
      name: "Amp",
      tagline: "Crit as an Amp skill",
      logo: %{
        light: "/images/integrations/ampcode-light.svg",
        dark: "/images/integrations/ampcode-dark.svg"
      },
      page_title: "Crit + Amp - review AI plans inline",
      meta:
        "Install crit's Amp skill. Drops .agents/skills/crit/ and .agents/skills/crit-cli/ (or ~/.config/agents/skills/ globally) so Amp auto-loads the review workflow.",
      intro:
        "Amp auto-discovers skills from .agents/skills/ (project) and ~/.config/agents/skills/ (global). The crit skill activates whenever Amp plans or reviews code.",
      command: "crit install ampcode",
      components: [:crit_command, :crit_cli_skill]
    },
    %{
      id: "windsurf",
      name: "Windsurf",
      tagline: "A Windsurf rule for Crit",
      logo: %{
        light: "/images/integrations/windsurf-light.svg",
        dark: "/images/integrations/windsurf-dark.svg"
      },
      page_title: "Crit + Windsurf - review plans before coding",
      meta:
        "Install crit's Windsurf rule. Drops .windsurf/rules/crit.md so Cascade always knows to launch Crit for plan review before writing code.",
      intro:
        "Windsurf's Cascade auto-loads rules from .windsurf/rules/. crit installs a single rule that defines the review loop: write a plan, run crit on it, address each inline comment, implement.",
      command: "crit install windsurf",
      no_global: true,
      components: [:crit_rule]
    },
    %{
      id: "cline",
      name: "Cline",
      tagline: "A Cline rule for Crit",
      logo: %{
        light: "/images/integrations/cline-light.svg",
        dark: "/images/integrations/cline-dark.svg"
      },
      page_title: "Crit + Cline - review plans before coding",
      meta:
        "Install crit's Cline rule. Drops .clinerules/crit.md so Cline follows the plan-first review loop with inline feedback before any code change.",
      intro:
        "Cline auto-loads every file under .clinerules/. crit drops a single rule there that walks the agent through the review loop. Cline has no skills or slash commands, so the rule carries the workflow.",
      command: "crit install cline",
      components: [:crit_rule]
    },
    %{
      id: "aider",
      name: "Aider",
      tagline: "Crit conventions for Aider",
      logo: nil,
      page_title: "Crit + Aider - inline plan review",
      meta:
        "Use Crit with Aider by appending the crit conventions to your CONVENTIONS.md. Aider then follows the plan-first review loop with inline feedback before any code change.",
      intro:
        "Aider has no skills or plugins. It reads conventions from CONVENTIONS.md (or any file passed via --read or .aider.conf.yml). Append the crit conventions and Aider follows the plan-first review loop on every change.",
      command: nil,
      manual:
        "Append integrations/aider/CONVENTIONS.md from the crit repo to your project's CONVENTIONS.md.",
      components: [:crit_rule]
    }
  ]

  @components %{
    crit_command: %{
      label: "/crit slash command",
      summary:
        "Starts the review loop. The agent launches Crit, waits for your inline comments, then revises until you approve.",
      use_cases: [
        %{
          title: nil,
          desc: nil,
          example_label: "In your agent's chat:",
          example: "/crit"
        }
      ]
    },
    codex_crit_command: %{
      label: "$crit skill",
      summary:
        "Starts the review loop when you type $crit in Codex chat. The agent launches Crit, waits for your inline comments, then revises until you approve.",
      use_cases: [
        %{
          title: nil,
          desc: nil,
          example_label: "In your agent's chat:",
          example: "$crit"
        }
      ]
    },
    crit_cli_skill: %{
      label: "crit-cli skill",
      summary:
        "Auto-activates when the agent works with review files, shares a review, or syncs to a PR. No manual invocation. Talk to the agent normally and it picks the right crit subcommand.",
      use_cases: [
        %{
          title: "Spawn a team of agents to review the work",
          desc:
            "Your main agent runs /crit and dispatches reviewer subagents. Each one leaves inline comments via crit. You scan the comments and decide which ones to act on.",
          example_label: "In your agent's chat:",
          example:
            "Run /crit and spawn a team of agents to use crit to review the work. I'll decide which comments to proceed with."
        },
        %{
          title: "Review from your phone",
          desc:
            "The share URL renders on mobile, so you can leave inline comments from the couch while the agent keeps grinding.",
          example_label: "In your agent's chat:",
          example: "Share the current review with crit and send me the link."
        }
      ]
    },
    plan_hook: %{
      label: "Plan-mode review hook",
      summary:
        "Intercepts Claude Code's ExitPlanMode and sends the plan to Crit for inline review. You comment line-by-line, the agent revises, and plan mode doesn't exit until you approve. Ships only with the marketplace plugin.",
      use_cases: [
        %{
          title: nil,
          desc: nil,
          example_label: "Disable per-shell or globally:",
          example: "export CRIT_PLAN_REVIEW=off"
        }
      ]
    },
    codex_plan_hook: %{
      label: "Proposed-plan review hook",
      summary:
        "Intercepts Codex's Stop hook when the agent proposes a plan in Plan mode. Reads the in-chat <proposed_plan>, writes it to disk, and runs crit plan-hook --mode codex so you can comment inline before the turn ends. Ships only with crit install codex-plugin - bare $crit needs a file path and cannot review in-chat plans on its own.",
      use_cases: [
        %{
          title: nil,
          desc: nil,
          example_label: "Disable per-shell or globally:",
          example: "export CRIT_PLAN_REVIEW=off"
        }
      ]
    },
    crit_rule: %{
      label: "Crit rule",
      summary:
        "A single rules file the agent loads for every conversation in this project. It defines the review loop: write a plan, launch crit $PLAN_FILE, read the resulting review file, address each comment, repeat.",
      use_cases: [
        %{
          title: nil,
          desc: nil,
          example_label: "Prompt the agent:",
          example: "Write a plan for the auth refactor, then run crit on it."
        }
      ]
    }
  }

  @doc "Returns the list of supported integration tools."
  def tools, do: @tools

  @doc "Returns the map of reusable component descriptions keyed by id."
  def components, do: @components

  @doc """
  Looks up a tool by its `id`.

  Returns `{:ok, tool}` or `:error` if no tool matches.
  """
  def get_tool(id) when is_binary(id) do
    case Enum.find(@tools, &(&1.id == id)) do
      nil -> :error
      tool -> {:ok, tool}
    end
  end

  @doc """
  Fetches a component by id, raising a useful error if it's missing.

  Used from templates where a missing key is a programming error (a tool's
  `:components` list referenced a component that doesn't exist).
  """
  def fetch_component!(id) when is_atom(id) do
    case Map.fetch(@components, id) do
      {:ok, component} ->
        component

      :error ->
        raise ArgumentError,
              "unknown integration component #{inspect(id)} - " <>
                "check Crit.Integrations.@components for valid keys"
    end
  end
end
