# @agoodway/goodbase-search-react

React search controls for resources declared with Goodbase Search. They combine
the hooks in `@agoodway/goodbase-react` with the components in
`@agoodway/goodbase-ui`. Mount them inside the `QueryClientProvider` and
`AuthProvider` described in the `@agoodway/goodbase-react` README, and import
`@agoodway/goodbase-ui/styles.css`.

```tsx
<ResourceSearch accountSlug={slug} resource="customers" />

<ResourceAutocomplete
  accountSlug={slug}
  resource="customers"
  label="Customer"
  value={customerId}
  onChange={setCustomerId}
/>
```

- `ResourceSearch` shows results for one resource or groups for several. Pass `q`
  and `onQChange` to control the term, and `renderLink` to use your router's links.
- `ResourceAutocomplete` picks one record, or several with `multiple`. It keeps the
  selection when a lookup fails and removes only records the server confirms are gone.
- `RelatedRecords` finds records similar to `sourceId`, or checks a draft `query` for
  duplicates. It sends a request only when the user clicks its button.

See the [Search guide](https://github.com/agoodway/goodbase/blob/main/docs/features/search/README.md)
to declare resources and refresh the generated types.
