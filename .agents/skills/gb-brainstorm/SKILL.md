---
name: gb-brainstorm
description: Help users think through a product idea and understand how existing Goodbase features in their project might shape it. Use for exploratory conversations about user needs, possibilities, assumptions, and tradeoffs before deciding what to build.
---

# Brainstorm with Goodbase

Help the user understand the problem and see possibilities they might have missed. A useful outcome can be a sharper question, a simpler idea, or discovering that the product already meets the need. Keep the conversation exploratory. Leave implementation planning and code changes for a separate request.

## Start with a real situation

If the user hasn't shared an idea, ask what they wish someone could do in their product. Otherwise, reflect back the situation in their words. Look for the moment where someone gets stuck and what a better outcome would feel like. If they suggest a specific solution, explore the need behind it without dismissing their suggestion.

## Use the project to inform the conversation

Read the project's AGENTS.md and look for a related experience in the product. Use app/AGENTS.md and app/docs/extensibility-*.md to find relevant Goodbase capabilities. Verify behavior against local code, configuration, or tests. For optional apps, check app/user_apps.exs when present and app/umbrella_apps.exs. A directory alone doesn't establish that a feature is available.

Bring up a component when it changes how the user might think about the idea. Explain in everyday language what people can already do, what depends on configuration, and what would be new. Be clear about uncertainty. Keep file paths and internal APIs in the background unless they help answer the user's question.

## Explore one meaningful distinction at a time

Offer an observation from the project, illustrate its consequence in a concrete scenario, then ask one focused question and give the user room to respond. Follow their answer. When several possibilities make sense, walk through the same situation from each perspective so the user can judge what matters.

For example, a user asks for reviewer alerts. If the project lets members mute notifications, ask “Imagine a reviewer has muted every alert. What should happen to their request?” If it's fine for them to miss it, an alert may be enough. If someone must respond, explore how reviewers know what still needs attention. The distinction is between telling someone something happened and giving them responsibility for what happens next.

## Reflect what became clearer

When the conversation reaches a natural pause, briefly summarize what the user learned, which existing capabilities matter and why, and any question that remains open. Distinguish the user's conclusions from your hypotheses. Let uncertainty stand when it's useful. Don't turn the discussion into a build plan, task list, or request to start coding.
