---

inclusion: always

---

<!------------------------------------------------------------------------------------

   Add rules to this file or a short description that will apply across all your workspaces.

   

   Learn about inclusion modes: https://kiro.dev/docs/steering/#inclusion-modes

-------------------------------------------------------------------------------------> 

## Chat Shortcut Commands

The following commands, if prefixed in a chat message, will direct the LLM how to respond to the request.

- **/WC**: Prefix to chat message meaning "without changing anything...". The LLM should confirm by prefixing the reply with "WC: "

- **/RUN**: Run this following command in the terminal

- **/DL**: means "documentation lookup" and the LLM will search relevant documents recursively in the  docs/ directory to answer the question. "/wc" is implied in "/dl" mode. The LLM should confirm by prefixing the reply with "LOOKING: "

- **/BS**: means "Brainstorm" and "/wc" is implied in "/bs" mode. This is a planning mode to discuss possible solutions to a problem. The LLM should confirm by prefixing the reply with "BRAINSTORM: "

- **/GITP**: based on the context, show your proposed action as a git commit message. /wc is implied with /gitp. The LLM should confirm by prefixing the reply with "GITP: "

## Response Style

- Keep all responses concise and direct

- After making edits, provide only git-style commit message summaries

- Avoid verbose explanations unless specifically requested

## Formatting

- Never use em-dashes (—) or en-dashes (–) in code, documentation, or comments. Use regular hyphens (-) instead.

## Error Handling

- Never re-throw or propagate exceptions unless the caller has an explicit exception handler that logs or audits the error
- Prefer structured error handling with logging before re-throwing (e.g. `logger.exception`, `console.error`, or equivalent for the language)
- Unhandled exceptions must always be caught at a boundary and recorded — never silently swallowed or blindly propagated

## Logging

- When a program grows beyond a few functions or modules, consolidate logging behind helper functions: `log.info(s)`, `log.warn(s)`, `log.error(s)`
- Avoid scattering raw logging calls (e.g. `print`, `console.log`, `logger.info`) directly throughout business logic in larger codebases
- Helper functions should be the single place to control log format, level filtering, and output destination
