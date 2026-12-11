// Only the server reorders the stream. The drag gesture sends two existing IDs.
export function bindRoutingDrag(hook) {
  const controller = new AbortController()
  const on = (name, fn) => hook.el.addEventListener(name, fn, {signal: controller.signal})
  let source, target
  function clearTarget() {
    target?.classList.remove("ring-2", "ring-primary")
    target = null
  }
  on("dragstart", event => {
    const handle = event.target.closest("[data-routing-handle]")
    if (!handle) return
    source = handle.closest("[data-step-id]")
    event.dataTransfer.effectAllowed = "move"
    event.dataTransfer.setData("text/plain", source.dataset.stepId)
    event.dataTransfer.setDragImage(source, 20, 20)
  })
  on("dragover", event => {
    if (!source) return
    const row = event.target.closest("[data-step-id]")
    if (target !== row) clearTarget()
    if (!row || row === source) return
    event.preventDefault()
    target = row
    target.classList.add("ring-2", "ring-primary")
  })
  on("drop", event => {
    if (!source || !target) return
    event.preventDefault()
    hook.pushEvent("drop_step", {id: source.dataset.stepId, target: target.dataset.stepId})
    clearTarget()
    source = null
  })
  on("dragend", () => {
    clearTarget()
    source = null
  })
  const dirty = () => hook.el.querySelector("#routing-draft")
  window.addEventListener("beforeunload", event => {
    if (!dirty()) return
    event.preventDefault()
    event.returnValue = true
  }, {signal: controller.signal})
  document.addEventListener("click", event => {
    if (!dirty() || event.defaultPrevented || event.metaKey || event.ctrlKey || event.shiftKey) return
    const link = event.target.closest("a[href]")
    if (!link || link.target === "_blank" || link.dataset.phxLink === "patch" || link.getAttribute("href").startsWith("#")) return
    if (!window.confirm("Leave this router and discard the unapplied routing draft?")) {
      event.preventDefault()
      event.stopImmediatePropagation()
    }
  }, {capture: true, signal: controller.signal})
  return () => controller.abort()
}
