// Adds a Copy button to every code figure and install line on the page.
export function initCopyButtons(root: ParentNode = document): void {
  for (const pre of root.querySelectorAll<HTMLPreElement>(".g-code pre, pre.dep-line")) {
    if (pre.parentElement?.classList.contains("copy-wrap")) continue;
    const wrap = document.createElement("div");
    wrap.className = "copy-wrap";
    pre.replaceWith(wrap);
    wrap.append(pre);

    const button = document.createElement("button");
    button.type = "button";
    button.className = "copy-btn annot";
    button.textContent = "Copy";
    button.setAttribute("aria-label", "Copy code to clipboard");
    let reset: number | undefined;
    button.addEventListener("click", async () => {
      try {
        await navigator.clipboard.writeText(pre.innerText);
        button.textContent = "Copied";
      } catch {
        button.textContent = "Copy failed";
      }
      window.clearTimeout(reset);
      reset = window.setTimeout(() => (button.textContent = "Copy"), 1600);
    });
    wrap.append(button);
  }
}
