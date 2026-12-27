"use strict";

const root = document.body.dataset.root;
const dialog = document.querySelector("dialog");
const trigger = document.querySelector(".find");
const input = dialog.querySelector("input");
const results = dialog.querySelector(".results");
const statusLine = dialog.querySelector("[role=status]");

function search() {
  if (!window.ccIndex) return;
  const query = input.value.trim().toLowerCase().replace(/^crystalclick::/, "");
  const words = query.split(/\s+/);
  const matches = [];
  for (const [group, title, url] of window.ccIndex) {
    const name = title.toLowerCase();
    const haystack = name + " " + group.toLowerCase();
    if (!words.every(word => haystack.includes(word))) continue;
    const score = name === query ? 0 : name.startsWith(query) ? 1 :
      name.split(/[.#:]/).includes(query) ? 2 : name.includes(query) ? 3 : 4;
    matches.push({score, group, title, url});
    if (!query && matches.length === 8) break;
  }
  matches.sort((a, b) => a.score - b.score);
  statusLine.textContent = !query ? "Start here" : matches.length ?
    "Showing " + Math.min(30, matches.length) + " of " + matches.length : "No results. Try Client, Native or OfflineCatalog.";
  results.replaceChildren();
  for (const item of matches.slice(0, 30)) {
    const link = document.createElement("a");
    link.href = root + item.url;
    link.textContent = item.title;
    const group = document.createElement("small");
    group.textContent = item.group;
    link.append(group);
    link.addEventListener("click", () => dialog.close());
    results.append(link);
  }
  results.scrollTop = 0;
}

function openSearch() {
  if (dialog.open) return;
  dialog.showModal();
  input.select();
  if (window.ccIndex) return search();
  statusLine.textContent = "Loading index…";
  const loader = document.createElement("script");
  loader.src = root + "assets/search-data.js";
  loader.onload = search;
  loader.onerror = () => { statusLine.textContent = "Search index unavailable. See the API links on the home page."; };
  document.head.append(loader);
}

if (dialog.showModal) {
  trigger.hidden = false;
  if (!/Mac|iPhone|iPad/.test(navigator.platform)) trigger.querySelector("kbd").textContent = "Ctrl K";
  trigger.addEventListener("click", openSearch);
  document.addEventListener("keydown", event => {
    if ((event.ctrlKey || event.metaKey) && event.key.toLowerCase() === "k") {
      event.preventDefault();
      openSearch();
    }
  });
  input.addEventListener("input", search);
  dialog.addEventListener("keydown", event => {
    const current = document.activeElement;
    if (event.key === "Enter" && current === input) {
      event.preventDefault();
      results.firstElementChild?.click();
    }
    if (event.key === "ArrowDown" || event.key === "ArrowUp") {
      event.preventDefault();
      const next = event.key === "ArrowDown" ?
        (current === input ? results.firstElementChild : current.nextElementSibling) :
        (current === input ? results.lastElementChild : current.previousElementSibling);
      (next || input).focus();
    }
  });
}

const menu = document.querySelector(".menu");
if (menu && matchMedia("(max-width: 820px)").matches) menu.open = false;

const tabs = document.querySelectorAll("[data-example]");
for (const tab of tabs) {
  tab.addEventListener("click", () => {
    for (const button of tabs) {
      button.setAttribute("aria-pressed", String(button === tab));
      document.getElementById(button.dataset.example).hidden = button !== tab;
    }
  });
}

if (navigator.clipboard) {
  for (const pre of document.querySelectorAll("pre")) {
    const code = pre.querySelector("code");
    if (!code) continue;
    const box = document.createElement("div");
    box.className = "code-box";
    pre.replaceWith(box);
    const copy = document.createElement("button");
    copy.className = "copy";
    copy.textContent = "Copy";
    copy.setAttribute("aria-live", "polite");
    copy.addEventListener("click", async () => {
      try {
        await navigator.clipboard.writeText(code.textContent);
        copy.textContent = "Copied";
      } catch {
        copy.textContent = "Select text";
      }
      setTimeout(() => { copy.textContent = "Copy"; }, 2000);
    });
    box.append(pre, copy);
  }
}
