export RELEASE_DISTRIBUTION=sname RELEASE_NODE="$db"
"$bin/server" &
server=$!
for attempt in {1..30}; do
  kill -0 "$server"
  if port=$("$bin/goodbase" rpc '
    {:ok, {{127, 0, 0, 1}, port}} = GoodBaseWeb.Endpoint.server_info(:http)
    IO.puts(port)
  ' 2>/dev/null) && [[ $port =~ ^[0-9]+$ ]]; then
    break
  fi
  sleep 1
done
[[ $port =~ ^[0-9]+$ ]] || { echo "Release did not start" >&2; exit 1; }

"$bin/goodbase" rpc '
  for id <- ["acme.loyalty", "acme.settings"] do
    true = GoodBase.Plugins.Installed.ready?(nil, id)
  end
'
for path in users/log-in assets/css/app.css assets/js/app.js; do
  status=$(curl -fsS --max-time 10 -o response -w '%{http_code}' "http://127.0.0.1:$port/$path")
  test "$status" = 200
  test -s response
  case "$path" in
    *.js) marker=NativeItems ;;
    *.css) marker=.native-items ;;
    *) continue ;;
  esac
  if [[ $phase == installed ]]; then
    grep -Fq "$marker" response
  elif grep -Fq "$marker" response; then
    echo "Retired plugin still served in $path" >&2
    exit 1
  fi
done
echo "Legacy plugin release smoke passed"
"$bin/goodbase" rpc '
  catalog = GoodBase.Plugins.catalog()
  active = Map.has_key?(catalog.by_id, "acme.native")
  ^active = AcmeNative.Router in GoodBaseWeb.ApiRouter.routers()
  conn = Plug.Test.conn(:get, "/dashboard/accounts/shop/native")
  ^active = not is_nil(GoodBaseWeb.RouterRegistry.lookup(catalog, :browser_router, conn))
  if active do
    true = GoodBase.Plugins.Installed.ready?(nil, "acme.native")
    true = is_pid(Process.whereis(AcmeNative.Worker))
  else
    [%{id: "acme.native"}] = catalog.retained
    false = Code.ensure_loaded?(AcmeNative.Entry)
  end
  IO.puts(if active, do: "installed", else: "retired")
' > phase
grep -Fx "$phase" phase
