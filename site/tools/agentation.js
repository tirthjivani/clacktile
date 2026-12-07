// Local preview only: the Agentation feedback toolbar (https://www.agentation.com).
// Click its icon (bottom right), click any element, write a note, then copy
// the result and paste it to a coding agent; with the agentation MCP server
// running, the agent can read the notes directly.
//
// index.html and brand.html import this file only when the page is served
// from localhost or 127.0.0.1, and tools/ is never deployed (.vercelignore),
// so the public site does not load it. Agentation is a React component; the
// site has no build step, so React and the toolbar come from esm.sh, pinned.

const REACT = "19.3.1";
const AGENTATION = "3.1.2";

const [{ createElement }, { createRoot }, { Agentation }] = await Promise.all([
  import(`https://esm.sh/react@${REACT}`),
  import(`https://esm.sh/react-dom@${REACT}/client?deps=react@${REACT}`),
  import(`https://esm.sh/agentation@${AGENTATION}?deps=react@${REACT},react-dom@${REACT}`),
]);

const host = document.createElement("div");
host.id = "agentation-root";
document.body.append(host);
createRoot(host).render(createElement(Agentation, { endpoint: "http://localhost:4747" }));
