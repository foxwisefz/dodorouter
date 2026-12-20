import {nextRow} from "./commands"

const selectedSelector = "#logs [data-selected], #app-conversations [data-selected], #app-captures [data-selected], #session-timeline > [data-selected]"
// Page-level listeners survive LiveView patches. A navigation rebuilds the
// request stream, so keep a row anchor rather than a scroll offset.
const byId = id => document.getElementById(id)
let anchor
let nextPage = false

document.addEventListener("click", event => {
  const row = event.target.closest("#logs .request-open")?.closest("tr")
  if (row) anchor = {id: row.id, path: location.pathname + location.search, top: row.getBoundingClientRect().top}
  if (event.target.closest("#logs-older, #logs-newest")) nextPage = true
}, true)

window.addEventListener("phx:page-loading-stop", () => {
  if (!byId("request-logs")) return
  if (nextPage) {
    nextPage = false
    window.scrollTo(0, 0)
  } else if (anchor) {
    const previous = anchor
    anchor = null
    if (previous.path !== location.pathname + location.search) return
    requestAnimationFrame(() => {
      const row = byId(previous.id)
      if (row) window.scrollBy(0, row.getBoundingClientRect().top - previous.top)
    })
  }
})

function highlight(row) {
  const last = document.querySelector(selectedSelector)
  if (last) {
    delete last.dataset.selected
    last.classList.remove("bg-primary/10")
  }
  row.dataset.selected = "true"
  row.classList.add("bg-primary/10")
  row.scrollIntoView({block: "center"})
}

async function copyId(id) {
  const result = byId("request-copy-result")
  try {
    await navigator.clipboard.writeText(id)
    result.textContent = "ID copied"
  } catch {
    result.textContent = id
  }
  setTimeout(() => { result.textContent = "" }, 4000)
}

document.addEventListener("keydown", event => {
  if (event.defaultPrevented || event.altKey || event.metaKey || event.ctrlKey ||
      event.isComposing || event.target.isContentEditable ||
      event.target.closest("input, textarea, select, [role=textbox], [role=dialog]") ||
      document.querySelector("dialog[open], #go-to-modal:not(.hidden)")) return
  const detail = byId("request-detail")
  const activity = byId("app-search") && (byId("app-conversations") || byId("app-captures"))
  const list = byId("request-logs") || activity || byId("session-timeline")
  if (!detail && !list) return
  const key = event.key.toLowerCase()
  const selected = document.querySelector(selectedSelector)
  const link = activity ? selected : selected?.querySelector(".request-open, a[href^='/logs/']")
  if (list && (key === "j" || key === "k")) {
    const rows = Array.from(list.querySelectorAll("#logs tr:has(.request-open), a[data-entry-id], :scope > article[data-request-id]"))
    const next = nextRow(rows, selected, key)
    if (next) highlight(next)
  } else if (list && key === "f" && !byId("session-timeline")) {
    document.querySelector('#app-search input[name=q], #request-logs input[name="filters[request_id]"]')?.focus()
  } else if (list && key === "?" && byId("investigation-help")) {
    byId("investigation-help").open = !byId("investigation-help").open
  } else if (detail && key === "escape") {
    byId("log-back-link").click()
  } else if (detail && key === "t") {
    byId("log-trace-tab").click()
  } else if (key === "c" && (detail || selected) && !window.getSelection().toString()) {
    copyId((detail || selected).dataset.requestId || selected?.dataset.entryId)
  } else if (link && key === "enter" && !event.target.closest("a, button, summary")) {
    link.click()
  } else if (link && !activity && key === "t") {
    const url = new URL(link.href)
    url.searchParams.set("tab", "trace")
    location.assign(url)
  } else {
    return
  }
  event.preventDefault()
})
