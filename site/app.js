const $ = (selector) => document.querySelector(selector);
const panel = $("#panel");
const search = $("#catalog-search");
const category = $("#catalog-category");
const track = $("#catalog-track");
const sort = $("#catalog-sort");
const status = $("#result-status");
const toast = $("#toast");

// Images publish through the verity.supply proxy, which mirrors the build
// registry digest for digest.
const BUILD_REGISTRY = /ghcr\.io\/tektum\//g;
const PUBLIC_REGISTRY = "verity.supply/";
const UNCATEGORIZED = "Uncategorized";
const SEVERITY_ORDER = ["critical", "high", "medium", "low", "negligible", "unknown"];
const COMMANDS = { Pull: null, Signature: "signature", SBOM: "sbom", Provenance: "provenance" };
const COPY_ICON =
  '<svg width="17" height="17" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.6" aria-hidden="true"><rect x="5.5" y="5.5" width="8" height="8" rx="1.5"/><path d="M10.5 3V2.5h-8v8H3"/></svg>';

let groups = [];
let shown = [];
let selected = null;
let variant = null;
let command = "Pull";
// True once the visitor picks an image, so only a deliberate choice reaches the URL.
let picked = false;
let toastTimer;
// Counts toast changes, so a copy that finishes late cannot overwrite a newer message.
let toastTurn = 0;

function el(tag, className, text) {
  const element = document.createElement(tag);
  if (className) element.className = className;
  if (text !== undefined) element.textContent = text;
  return element;
}

function button(className, text) {
  const element = el("button", className, text);
  element.type = "button";
  return element;
}

const published = (value) => value.replace(BUILD_REGISTRY, PUBLIC_REGISTRY);
const pullCommand = (image) => `docker pull ${published(image.reference)}`;
const isFips = (image) => /-fips$/i.test(image.version);
// Suffixed builds such as 4.0-dev or 25-jre.
const isFlavor = (image) => /-[a-z]/i.test(image.version);
const queryWords = () => search.value.toLowerCase().split(/\s+/).filter(Boolean);
const hasWords = (text, words) => words.every((word) => text.includes(word));
// A category describes the image name, so every version reports the headline's.
const categoryOf = (group) => group.headline.category ?? UNCATEGORIZED;

// Catalog links are schema-constrained to GitHub; refuse anything else so a
// malformed catalog cannot inject a javascript: or off-site href.
function githubUrl(value) {
  return typeof value === "string" && value.startsWith("https://github.com/tektum/verity-images/") ? value : null;
}

function knownUnfixable(image) {
  const counts = image.scan.final ?? image.scan.all ?? {};
  const present = SEVERITY_ORDER.filter((severity) => Number(counts[severity]) > 0);
  return present.map((severity) => `${counts[severity]} ${severity}`).join(", ") || "None known";
}

function rebuilt(image) {
  const date = new Date(image.validatedAt);
  return Number.isNaN(date.getTime()) ? "Not recorded" : date.toISOString().slice(0, 10);
}

// Stable id for one catalog record; a name can have several versions.
function imageSlug(image) {
  const version = image.version
    .toLowerCase()
    .replace(/[^a-z0-9.-]+/g, "-")
    .replace(/-{2,}/g, "-")
    .replace(/^-|-$/g, "");
  return `${image.name}-${version}`;
}

function compareVersionDesc(left, right) {
  return right.version.localeCompare(left.version, undefined, { numeric: true });
}

// The newest plain build headlines a group; other flavors follow it, FIPS last.
function groupImages(images) {
  const byName = new Map();
  for (const image of images) {
    if (!byName.has(image.name)) byName.set(image.name, []);
    byName.get(image.name).push(image);
  }
  return [...byName].map(([name, variants]) => {
    variants.sort(
      (left, right) =>
        isFips(left) - isFips(right) || isFlavor(left) - isFlavor(right) || compareVersionDesc(left, right),
    );
    for (const image of variants) {
      image.label = [image.name, image.version, ...image.tags].join(" ").toLowerCase();
      image.text = `${image.label} ${image.track} ${image.description}`.toLowerCase();
    }
    const group = {
      name,
      variants,
      headline: variants[0],
      logo: Object.hasOwn(LOGOS, name) ? LOGOS[name] : null,
    };
    group.element = group.logo ? buildTile(group) : buildRow(group);
    setBuild(group, group.headline);
    return group;
  });
}

function selectButton(group) {
  const element = button("select");
  element.addEventListener("click", (event) => {
    choose(group);
    // Keyboard activation (detail 0) moves on to the panel; Escape returns.
    if (event.detail === 0) panel.querySelector("h2").focus({ preventScroll: true });
  });
  return element;
}

function copyButton(group) {
  const element = button("copy");
  element.innerHTML = COPY_ICON;
  element.title = "Copy pull command";
  element.addEventListener("click", () => {
    choose(group);
    copy(pullCommand(group.build), group.build);
  });
  return element;
}

function buildTile(group) {
  const tile = el("li", "tile");
  const select = selectButton(group);
  const logo = document.createElementNS("http://www.w3.org/2000/svg", "svg");
  const path = document.createElementNS("http://www.w3.org/2000/svg", "path");
  logo.setAttribute("viewBox", "0 0 24 24");
  logo.setAttribute("aria-hidden", "true");
  path.setAttribute("d", group.logo);
  logo.append(path);
  const label = el("span");
  label.append(el("b", "", group.name), " ", el("small", "version"));
  select.append(logo, label);
  tile.append(select, copyButton(group));
  return tile;
}

function buildRow(group) {
  const row = el("tr");
  const name = el("th");
  name.scope = "row";
  const select = selectButton(group);
  select.textContent = group.name;
  name.append(select);
  const action = el("td", "action");
  action.append(copyButton(group));
  row.append(
    name,
    el("td", "version"),
    el("td", "category", categoryOf(group)),
    el("td", "findings"),
    el("td", "rebuilt"),
    action,
  );
  return row;
}

// The one build that satisfies the whole search: a match on version or tag beats one in the description.
function matchingBuild(group, words) {
  const builds = group.variants.filter(
    (image) => (track.value === "all" || image.track === track.value) && hasWords(image.text, words),
  );
  return builds.find((image) => hasWords(image.label, words)) ?? builds[0];
}

// Points a tile or row at the build it shows, selects and copies.
function setBuild(group, build) {
  if (group.build === build) return;
  group.build = build;
  const values = { version: build.version, findings: knownUnfixable(build), rebuilt: rebuilt(build) };
  for (const [name, value] of Object.entries(values)) {
    const cell = group.element.querySelector(`.${name}`);
    if (cell) cell.textContent = value;
  }
  group.element.querySelector(".copy").setAttribute("aria-label", `Copy pull command for ${group.name} ${build.version}`);
}

function show(group, image = group?.build) {
  hideToast();
  selected?.element.classList.remove("selected");
  selected?.element.querySelector(".select").removeAttribute("aria-current");
  selected = group ?? null;
  variant = image ?? null;
  command = "Pull";
  selected?.element.classList.add("selected");
  selected?.element.querySelector(".select").setAttribute("aria-current", "true");
  renderPanel();
}

function choose(group, image) {
  picked = true;
  show(group, image);
  sync();
}

function choiceGroup(label, items, current, onPick) {
  const group = el("div", "choices");
  group.setAttribute("role", "group");
  group.setAttribute("aria-label", label);
  items.forEach((item, index) => {
    const choice = button("pill", item);
    choice.setAttribute("aria-pressed", String(item === current));
    choice.addEventListener("click", () => {
      onPick(index);
      renderPanel();
      panel.querySelectorAll(`[aria-label="${label}"] button`)[index].focus();
    });
    group.append(choice);
  });
  return group;
}

function facts(entries) {
  const list = el("dl");
  for (const [term, value] of entries) {
    const description = el("dd");
    description.append(value);
    list.append(el("dt", "", term), description);
  }
  return list;
}

function buildDetails(image) {
  const details = el("details", "more");
  details.append(el("summary", "", "Tags and build record"));
  const tags = el("div", "choices");
  const repository = published(image.registry);
  for (const tag of image.tags.slice(0, 5)) {
    const chip = button("pill", tag);
    chip.title = `Copy docker pull ${repository}:${tag}`;
    chip.setAttribute("aria-label", `Copy pull command for tag ${tag}`);
    chip.addEventListener("click", () => copy(`docker pull ${repository}:${tag}`, image, `tag ${tag}`));
    tags.append(chip);
  }
  // Digests published through the reusable workflow carry a --signer-workflow provenance command.
  const reusable = image.verification.provenance?.includes("--signer-workflow");
  const entries = [
    ["Source", image.sourceCommit ? `main @ ${image.sourceCommit.slice(0, 12)}` : "Commit not recorded"],
    ["Workflow", reusable ? "publish.yaml, called by build.yaml" : "build.yaml"],
    ["Provenance", reusable ? "SLSA Build L3" : "SLSA build provenance"],
    ["Track", image.track === "wolfi" ? "Wolfi" : "Patched"],
  ];
  const run = githubUrl(image.runUrl);
  if (run) {
    const link = el("a", "", `Run ${image.runId ?? run.split("/").pop()}`);
    link.href = run;
    entries.push(["Build log", link]);
  }
  details.append(tags, facts(entries));
  return details;
}

function renderPanel() {
  const detailsOpen = panel.querySelector(".more")?.open ?? false;
  panel.hidden = !selected;
  panel.replaceChildren();
  if (!selected) return;
  const image = variant;
  const open = panel.classList.contains("open");
  const heading = el("h2", "", selected.name);
  heading.tabIndex = -1;
  const expand = button("expand", open ? "Close" : "Details");
  expand.setAttribute("aria-expanded", String(open));
  expand.addEventListener("click", () => {
    panel.classList.toggle("open");
    renderPanel();
    panel.querySelector(".expand").focus();
  });
  panel.append(heading, expand, el("p", "", image.description));

  if (selected.variants.length > 1) {
    const versions = selected.variants.map((item) => item.version);
    panel.append(
      choiceGroup("Version", versions, image.version, (index) => {
        variant = selected.variants[index];
        picked = true;
        sync();
      }),
    );
  }
  const names = Object.keys(COMMANDS);
  panel.append(choiceGroup("Command", names, command, (index) => (command = names[index])));

  // GitHub attestations are looked up by the canonical ghcr.io name, so provenance stays as recorded.
  const check = image.verification[COMMANDS[command]] ?? "";
  const text = command === "Pull" ? pullCommand(image) : command === "Provenance" ? check : published(check);
  const primary = button("primary", command === "Pull" ? "Copy pull command" : `Copy ${command === "SBOM" ? command : command.toLowerCase()} check`);
  primary.addEventListener("click", () => copy(text, image, command === "Pull" ? undefined : `${command} check`));
  panel.append(el("code", "", text), primary);

  const entries = [
    ["Version", image.version],
    ["Policy", "0 fixable at publish time"],
    ["Known unfixable", knownUnfixable(image)],
    ["Category", categoryOf(selected)],
    ["Rebuilt", rebuilt(image)],
  ];
  if (isFips(image)) entries.push(["FIPS flavor", "Not CMVP validated"]);
  const details = buildDetails(image);
  details.open = detailsOpen;
  panel.append(facts(entries), details);
}

function rank(group, query) {
  if (group.name === query) return 0;
  if (group.name.startsWith(query)) return 1;
  return group.name.includes(query) ? 2 : 3;
}

function compareGroups(left, right) {
  if (sort.value === "newest") return compareVersionDesc(left.build, right.build);
  if (sort.value === "recent") {
    const difference = (right.build.validatedAt ?? "").localeCompare(left.build.validatedAt ?? "");
    return difference || left.name.localeCompare(right.name);
  }
  return left.name.localeCompare(right.name);
}

function render({ keep = false } = {}) {
  if (!groups.length) return;
  const words = queryWords();
  const query = words[0];
  const matches = groups
    .filter((group) => {
      if (category.value && categoryOf(group) !== category.value) return false;
      const build = matchingBuild(group, words);
      if (build) setBuild(group, build);
      return build;
    })
    .sort((left, right) => (query ? rank(left, query) - rank(right, query) : 0) || compareGroups(left, right));
  const tiles = matches.filter((group) => group.logo);
  const rows = matches.filter((group) => !group.logo);
  // Arrow keys follow the order on screen: tiles, then rows.
  shown = [...tiles, ...rows];

  $("#shelf").replaceChildren(...tiles.map((group) => group.element));
  $("#list").replaceChildren(...rows.map((group) => group.element));
  $("#shelf-section").hidden = tiles.length === 0;
  $("#list-section").hidden = rows.length === 0;
  $("#empty-state").hidden = shown.length > 0;
  const filtered = shown.length < groups.length;
  $("#list-title").textContent = filtered
    ? `${rows.length} ${tiles.length ? "more " : ""}${rows.length === 1 ? "match" : "matches"}`
    : `${rows.length} more images`;
  $("#list-link").hidden = !tiles.length || !rows.length;
  $("#list-link").textContent = `Go to the list (${rows.length})`;

  if (!keep) {
    picked = false;
    // The best match can be a row, so take it from the ranked order. On equal rank prefer a logo.
    const best = query
      ? matches.reduce((top, group) => {
          const difference = rank(group, query) - rank(top, query);
          return difference < 0 || (difference === 0 && group.logo && !top.logo) ? group : top;
        }, matches[0])
      : shown[0];
    show(!query && !filtered ? (groups.find((group) => group.name === "caddy") ?? best) : best);
  }
  sync();
}

// Mirrors the current results and selection to the status line and the URL.
function sync() {
  status.textContent = `${shown.length} of ${groups.length} images`;
  if (variant) status.append(el("span", "visually-hidden", `, ${variant.name} ${variant.version} selected`));
  const params = new URLSearchParams();
  if (search.value.trim()) params.set("q", search.value.trim());
  if (category.value) params.set("category", category.value);
  if (track.value !== "all") params.set("track", track.value);
  if (sort.value !== "name") params.set("sort", sort.value);
  if (picked && variant) params.set("open", imageSlug(variant));
  const query = params.toString();
  history.replaceState(null, "", `${location.pathname}${query ? `?${query}` : ""}${location.hash}`);
}

function restoreFromUrl() {
  const params = new URLSearchParams(location.search);
  // Text typed while the catalog was loading wins over the link.
  const typed = search.value !== "";
  search.value ||= params.get("q") ?? "";
  for (const [key, control] of Object.entries({ category, track, sort })) {
    const value = params.get(key);
    if ([...control.options].some((option) => option.value === value)) control.value = value;
  }
  render();
  const open = typed ? null : params.get("open");
  for (const group of open ? groups : []) {
    const image = group.variants.find((item) => imageSlug(item) === open);
    if (!image) continue;
    picked = true;
    show(group, image);
    sync();
    group.element.scrollIntoView({ block: "center" });
    return;
  }
}

function catalogShape(value) {
  return (
    value?.schemaVersion === 2 &&
    Array.isArray(value.images) &&
    value.images.length > 0 &&
    value.images.every(
      (image) =>
        typeof image.name === "string" &&
        typeof image.reference === "string" &&
        Array.isArray(image.tags) &&
        image.verification,
    )
  );
}

async function loadCatalog() {
  const response = await fetch("catalog.json", { headers: { Accept: "application/json" } });
  if (!response.ok) throw new Error(`catalog request failed: ${response.status}`);
  const catalog = await response.json();
  if (!catalogShape(catalog)) throw new Error("catalog schema is unsupported");
  groups = groupImages(catalog.images);

  const counts = new Map();
  for (const group of groups) counts.set(categoryOf(group), (counts.get(categoryOf(group)) ?? 0) + 1);
  const names = [...counts.keys()].sort((a, b) => (a === UNCATEGORIZED) - (b === UNCATEGORIZED) || a.localeCompare(b));
  category.append(...names.map((name) => new Option(`${name} (${counts.get(name)})`, name)));
  search.placeholder = `Search ${groups.length} images`;

  const time = $("#published-at");
  time.dateTime = catalog.publishedAt;
  time.textContent = `${new Date(catalog.publishedAt).toISOString().slice(0, 16).replace("T", " ")} UTC`;
  const source = $("#source-link");
  source.textContent = `commit ${catalog.source.commit.slice(0, 8)}`;
  source.href = githubUrl(catalog.source.runUrl) ?? source.href;
  $("#published").hidden = false;

  $("#results").setAttribute("aria-busy", "false");
  restoreFromUrl();
}

async function writeClipboard(text) {
  if (navigator.clipboard?.writeText) return navigator.clipboard.writeText(text);
  // The async clipboard needs a secure context, which plain-HTTP previews lack.
  const focused = document.activeElement;
  const carrier = el("textarea");
  carrier.value = text;
  carrier.readOnly = true;
  // Offscreen rather than transparent: a zero-opacity field selects nothing.
  carrier.style.cssText = "position:fixed;left:-9999px;top:0;width:1px;height:1px";
  document.body.append(carrier);
  carrier.select();
  const copied = document.execCommand("copy");
  carrier.remove();
  focused?.focus({ preventScroll: true });
  if (!copied) throw new Error("clipboard unavailable");
}

function hideToast() {
  toastTurn += 1;
  window.clearTimeout(toastTimer);
  toast.classList.remove("visible");
  // Emptied so that a repeat of the same copy is announced again.
  toast.textContent = "";
}

async function copy(text, image, what) {
  hideToast();
  const turn = toastTurn;
  const copied = await writeClipboard(text).then(() => true, () => false);
  if (turn !== toastTurn) return;
  if (copied) {
    toast.textContent = ["Copied", image.name, image.version, what].filter(Boolean).join(" ");
    toastTimer = window.setTimeout(hideToast, 2500);
  } else {
    // Stays until Escape or the next selection, so the command can be selected.
    toast.textContent = `Copy was blocked. Copy this by hand: ${text}`;
  }
  toast.classList.add("visible");
}

function clearFilters() {
  search.value = "";
  category.value = "";
  track.value = "all";
  render();
  search.focus();
}

search.addEventListener("input", () => render());
category.addEventListener("change", () => render());
track.addEventListener("change", () => render());
sort.addEventListener("change", () => render({ keep: true }));
$("#clear-filters").addEventListener("click", clearFilters);
$("#search-form").addEventListener("submit", (event) => {
  event.preventDefault();
  if (variant) copy(pullCommand(variant), variant);
});
search.addEventListener("keydown", (event) => {
  if (event.key === "Escape" && search.value) {
    event.preventDefault();
    search.value = "";
    render();
  }
  if ((event.key === "ArrowDown" || event.key === "ArrowUp") && shown.length) {
    event.preventDefault();
    const step = event.key === "ArrowDown" ? 1 : -1;
    choose(shown[(shown.indexOf(selected) + step + shown.length) % shown.length]);
    selected.element.scrollIntoView({ block: "nearest" });
  }
});
// On phones the open panel would cover whatever takes focus next, so it closes.
// The clipboard fallback borrows focus for its textarea and gives it back.
panel.addEventListener("focusout", ({ relatedTarget }) => {
  if (!panel.classList.contains("open") || !relatedTarget || panel.contains(relatedTarget)) return;
  if (relatedTarget.matches("textarea")) return;
  panel.classList.remove("open");
  renderPanel();
});
panel.addEventListener("keydown", (event) => {
  if (event.key !== "Escape") return;
  if (panel.classList.contains("open")) {
    panel.classList.remove("open");
    renderPanel();
  }
  // An image opened by link can be filtered out of the results.
  (selected.element.isConnected ? selected.element.querySelector(".select") : search).focus();
});
document.addEventListener("keydown", (event) => {
  if (event.key === "Escape") hideToast();
  if (event.key !== "/" || event.ctrlKey || event.metaKey || event.altKey) return;
  if (document.activeElement.matches("input, select")) return;
  event.preventDefault();
  search.focus();
});

loadCatalog().catch(() => {
  $("#results").setAttribute("aria-busy", "false");
  status.textContent = "Catalog unavailable";
  $("#error-state").hidden = false;
});
