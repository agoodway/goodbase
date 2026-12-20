# @agoodway/goodbase-ui

Import components from `@agoodway/goodbase-ui`. In a Tailwind v4 stylesheet, load
`tailwindcss`, `@agoodway/goodbase-theme/tokens.css`, then `@agoodway/goodbase-ui/styles.css`.
The SPA starter already does this. Components accept React 19 refs and
`className` for layout. The application owns navigation, API calls, and
resource state.

## Forms and navigation

```tsx
import { Button, Field, FormActions, Input, SkipLink } from "@agoodway/goodbase-ui"

function Profile({ error }: { error?: string }) {
  return (
    <>
      <SkipLink />
      <main id="main">
        <form method="post">
          <Field label="Name" required hint="Visible to your team" error={error}>
            <Input name="name" />
          </Field>
          <FormActions>
            <Button as="a" href="/">Cancel</Button>
            <Button type="submit" variant="primary">Save</Button>
          </FormActions>
        </form>
      </main>
    </>
  )
}
```

- Place one skip link before the first focusable control in the layout.
  Use `render={<Link to="/settings" />}` on a button to supply a router link.
- Give `Field` a single control that forwards native input attributes. It
  wires up the control ID, visible label, hint, error, and required state.
- `ChoiceGroup` uses an array of selected values for checkboxes and radios.
  `Combobox` uses one string. Pass `value` and `onChange` for controlled use.
  `Upload` reports selected or dropped files. The caller validates them,
  supplies the displayed file list and handles removal.
- Pass a mobile `label` to each `TableCell`. A sortable `TableHeaderCell`
  receives the current `sortDirection` and calls `onSort` with the next one.
- `Tabs` accepts `items` containing `value`, `label` and `content`. Use
  `defaultValue` for an initial selection or `value` and `onChange` for a
  controlled selection. `Breadcrumbs` accepts `renderItem` for parent links.
- Set `open` and handle `onClose` on `Dialog`, `ConfirmDialog`, and `Sheet`.
  Handle confirmation separately so the dialog can remain open on errors.
  Use `Menu` for actions and `Popover` for arbitrary content.

## Conversations

`Message` and `Bubble` use the conversation role `user`, `assistant`, or
`system`. Use `streaming` while a reply is arriving. `Composer` sends with
Enter and inserts a newline with Shift+Enter. Provide `onStop` while streaming.
The caller supplies attachment previews, reasoning text and run details.

Set the status of an `ApprovalCard` or `SecretCard` when the request is
resolved. Key cards by request ID so pending requests never share input state.
`SecretCard` clears its uncontrolled field before calling `onSubmit`. Keep
credentials out of summaries, logs, labels and other rendered content.

`Meter` takes a quantity and maximum in the same units. `warnAt` and
`errorAt` are percentages and default to 75 and 90.
