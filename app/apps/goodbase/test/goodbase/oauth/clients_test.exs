defmodule GoodBase.Oauth.ClientsTest do
  use GoodBase.DataCase, async: true

  @moduletag :mcp
  @moduletag :oauth

  alias Boruta.Ecto.Client
  alias GoodBase.Oauth
  alias GoodBase.Oauth.Clients

  @client_id "https://client.example/oauth/client.json"
  @javascript "javascript://evil.example/%0Aalert(document.domain)//"

  defp document(redirect_uris) do
    %{"client_id" => @client_id, "client_name" => "Example", "redirect_uris" => redirect_uris}
  end

  describe "Oauth.cimd_redirect_uri?/1" do
    test "accepts https with a host, loopback http and an allowlisted native-app scheme" do
      for uri <- [
            "https://client.example/callback",
            "http://127.0.0.1:6274/callback",
            "http://localhost/callback",
            "http://[::1]:8080/callback",
            "cursor://anysphere.cursor-mcp/oauth/callback",
            "cursor://anysphere.cursor-mcp/other"
          ] do
        assert Oauth.cimd_redirect_uri?(uri), "expected #{uri} to be accepted"
      end
    end

    test "refuses scripting, local and unknown schemes, and non-loopback http" do
      for uri <- [
            @javascript,
            "javascript:alert(1)",
            "JavaScript://x/%0Aalert(1)",
            "data:text/html,<script>alert(1)</script>",
            "vbscript:msgbox(1)",
            "file:///etc/passwd",
            "blob:https://client.example/abc",
            "about:blank",
            "evil://client.example/callback",
            "http://client.example/callback",
            "https:///no-host",
            "https://client.example/callback#fragment",
            " https://client.example/callback",
            "/relative/callback",
            "",
            nil,
            7
          ] do
        refute Oauth.cimd_redirect_uri?(uri), "expected #{inspect(uri)} to be refused"
      end
    end
  end

  describe "Oauth.client_redirect_url?/1" do
    test "allows http, https and an allowlisted native-app scheme" do
      assert Oauth.client_redirect_url?("https://client.example/cb?code=x")
      assert Oauth.client_redirect_url?("http://127.0.0.1/callback?code=x")
      assert Oauth.client_redirect_url?("cursor://anysphere.cursor-mcp/oauth/callback?code=x")
    end

    test "refuses any other scheme, no scheme, and control characters" do
      for url <- [
            @javascript,
            "data:text/html,x",
            "evil://x/cb",
            "//client.example/cb",
            " javascript:alert(1)",
            "java\tscript:alert(1)",
            "https://client.example/cb\n",
            nil
          ] do
        refute Oauth.client_redirect_url?(url), "expected #{inspect(url)} to be refused"
      end
    end
  end

  describe "upsert_cimd_client/2" do
    test "a document whose only redirect is javascript: is rejected and nothing is stored" do
      assert {:error, :invalid_document} =
               Clients.upsert_cimd_client(@client_id, document([@javascript]))

      refute Clients.get(@client_id)
    end

    test "a document with a mix keeps only the acceptable redirects" do
      assert {:ok, client} =
               Clients.upsert_cimd_client(
                 @client_id,
                 document([
                   @javascript,
                   "https://client.example/callback",
                   "data:text/html,x",
                   "http://127.0.0.1/callback",
                   "http://client.example/plain",
                   "cursor://anysphere.cursor-mcp/oauth/callback",
                   "evil://client.example/callback",
                   42
                 ])
               )

      assert client.redirect_uris == [
               "https://client.example/callback",
               "http://127.0.0.1/callback",
               "cursor://anysphere.cursor-mcp/oauth/callback"
             ]
    end

    test "a stored client refreshed to a javascript: redirect is rejected and left unchanged" do
      assert {:ok, client} =
               Clients.upsert_cimd_client(
                 @client_id,
                 document(["https://client.example/callback"])
               )

      assert {:error, :invalid_document} =
               Clients.upsert_cimd_client(@client_id, document([@javascript]))

      assert Repo.get!(Client, client.id).redirect_uris == ["https://client.example/callback"]
    end

    test "a refresh drops unacceptable redirects from the stored client" do
      assert {:ok, client} =
               Clients.upsert_cimd_client(
                 @client_id,
                 document(["https://client.example/callback"])
               )

      assert {:ok, updated} =
               Clients.upsert_cimd_client(
                 @client_id,
                 document([@javascript, "https://client.example/callback"])
               )

      assert updated.id == client.id
      assert Repo.get!(Client, client.id).redirect_uris == ["https://client.example/callback"]
    end
  end
end
