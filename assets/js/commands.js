const uuid = /^[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}$/i

export function commands(input, items) {
  const value = input.trim()
  if (!value) return items
  const prefix = /^(session|recording|request):\s*/i.exec(value)
  const id = value.slice(prefix?.[0].length || 0)
  const q = value.toLowerCase()
  const matches = items.filter(item => [item.label, ...(item.keywords || [])]
    .some(word => word.toLowerCase().includes(q)))
  if (!id) return matches
  const paths = {request: "/logs?request_id=", session: "/sessions?open=", recording: "/recordings?open="}
  const types = prefix ? [prefix[1].toLowerCase()] :
    uuid.test(id) ? ["request", "recording", "session"] : ["session", "recording"]
  return matches.concat(types.map(type => ({
    label: "Find " + type + " " + id, path: paths[type] + encodeURIComponent(id), icon: "clock"
  })))
}

export function contextCommands(doc) {
  return [
    ["Show request trace", "#log-trace-tab"],
    ["Compare request changes", "#log-changes-tab"],
    ["Show conversation", "#log-conversation-tab"],
    ["Open in Playground", "#open-playground"],
    ["Show latest exchanges", "#show-latest"],
    ["Newest exchanges first", "#order-newest"],
    ["Oldest exchanges first", "#order-oldest"],
    ["Toggle routing history", "#routing-history summary"],
    ["Search this list", "#activity-search input[type=search], #request-logs input[name='filters[request_id]']"]
  ].flatMap(([label, selector]) => {
    const target = doc.querySelector(selector)
    if (!target || target.disabled) return []
    return [{label, icon: "clock", run: () => target.matches("input") ? target.focus() : target.click()}]
  })
}

export function nextRow(rows, selected, key) {
  const index = rows.indexOf(selected)
  if (index < 0) return key === "j" ? rows[0] : rows.at(-1)
  return rows[index + (key === "j" ? 1 : -1)]
}
