defmodule GoodBase.SearchExample.Handbook do
  @moduledoc false
  use GoodBase.Search.Collection, name: :evaluation_handbook, sync: :sync

  retrieval do
    chunk_by(:tokens, max_tokens: 24, overlap: 8)
    embeddings(true)
  end

  def authorized?(scope), do: scope.reader
  def can_write?(_, _), do: true

  def documents do
    [
      {"receipt", "Invoice INV1042 lists the annual subscription and tax paid in May."},
      {"credit", "Credit note INV1043 reverses a duplicate annual subscription charge."},
      {"refunds",
       "Request a refund within thirty days of purchase. Include the receipt number and reason for return. Approved refund payments reach the original card within five business days."},
      {"returns", "Return unopened equipment with a prepaid shipping label for a full refund."},
      {"exchange",
       "Exchange damaged equipment for a replacement after sending photos to support."},
      {"card", "Replace an expired payment card in the billing settings before renewal."},
      {"cancel", "Cancel your subscription to stop automatic renewal at the end of the month."},
      {"address",
       "Edit the shipping address before dispatch. This leaves the billing address unchanged."},
      {"parcel", "Track a parcel using the carrier link in your dispatch email."},
      {"delays", "Report a missing parcel to the carrier after ten business days."},
      {"invite", "Invite a teammate by email from the workspace members page."},
      {"roles", "Only workspace owners can promote members to administrators."},
      {"export", "Download a CSV export of all transactions from the reports tab."},
      {"archive", "Archived reports remain available for seven years for tax purposes."},
      {"alerts", "Mute weekly email notifications in personal preferences."},
      {"profile", "Upload a square image to change your profile picture."}
    ]
  end

  def suite do
    judgments = [
      {"INV1042", ["receipt"]},
      {"INV1043", ["credit"]},
      {"refund", ["refunds", "returns"]},
      {"parcel", ["parcel", "delays"]},
      {"shipping address", ["address"]},
      {"CSV export", ["export"]},
      {"How long until my money comes back?", ["refunds"]},
      {"Where is my package?", ["parcel"]},
      {"How do I quit my plan?", ["cancel"]},
      {"Can I swap a broken device?", ["exchange"]},
      {"Add a colleague to our team", ["invite"]},
      {"Stop sending me the weekly digest", ["alerts"]},
      {"Who can make me an admin?", ["roles"]},
      {"How long do you keep old reports?", ["archive"]},
      {"parental leave", []},
      {"How do I grow tomatoes?", []},
      {"Does the subscription include dental insurance?", []}
    ]

    [
      resource: __MODULE__,
      corpus_version: "handbook-v1",
      scope_version: "reader-v1",
      unit: :source,
      k: 5,
      candidate_limit: 30,
      max_tokens: 4000,
      cases: for({q, ids} <- judgments, do: %{query: q, expected: ids, denied: ["private"]})
    ]
  end
end
