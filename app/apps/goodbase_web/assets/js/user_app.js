// A user app's LiveView hooks, added to upstream's in app.js. Upstream ships
// this file empty and never edits it, so a user app owns it.
//
// A user app with colocated hooks (`<script :type={Phoenix.LiveView.ColocatedHook}>`)
// replaces the line below with its own app's index, named by its OTP app:
//
//     export {hooks} from "phoenix-colocated/my_app_web"
//
// or merges them with hooks written here:
//
//     import {hooks as colocated} from "phoenix-colocated/my_app_web"
//     export const hooks = {...colocated, Chart: {mounted() {}}}
export const hooks = {}
