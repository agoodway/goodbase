// A head contribution can opt in with <meta name="gb-tab-tag" content="gb.example.tab">.
// Only the first routed LiveView join may carry the tag. Phoenix also calls
// params without an element for the transport URL and again on every rejoin.
export function connectOptions(params) {
  const key = document.head.querySelector('meta[name="gb-tab-tag"]')?.content
  if (!/^gb\.[a-z][a-z0-9_]{0,31}\.tab$/.test(key)) return {params}

  const base = {...params}
  delete base._gb_tab
  let tag
  try {
    const storage = window.sessionStorage
    tag = storage.getItem(key)
    if (tag !== null) storage.removeItem(key)
  } catch {
    // LiveSocket itself reads sessionStorage during construction.
    return {params: base, sessionStorage: {getItem: () => null, setItem() {}, removeItem() {}}}
  }

  // Canonical unpadded base64url of 16 bytes has four zero bits at the end.
  if (!/^[A-Za-z0-9_-]{21}[AQgw]$/.test(tag)) return {params: base}

  return {
    params(el) {
      const result = {...base}
      if (tag && el?.hasAttribute("data-phx-main")) {
        result._gb_tab = tag
        tag = null
      }
      return result
    },
  }
}
