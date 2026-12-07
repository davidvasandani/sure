class Assistant::Function::RefreshSync < Assistant::Function
  class << self
    def name
      "refresh_sync"
    end

    def description
      <<~INSTRUCTIONS
        Use this to queue a sync that fetches new transactions and balances
        from the user's connected institutions.

        Pass `connection_id` and `provider` (both from get_sync_status) to
        sync one connection; omit it to sync everything, as the app's "Sync" button
        does. A sync already started in the last few minutes is reused instead
        of starting another (`coalesced: true`).

        The sync runs in the background and can take minutes. Call
        get_sync_status afterwards to see the result; do not call this tool
        repeatedly, since providers limit how often they may be asked.
      INSTRUCTIONS
    end
  end

  def strict_mode?
    false
  end

  def params_schema
    build_schema(
      required: [],
      properties: {
        connection_id: {
          type: "string",
          description: "Connection id from get_sync_status. Omit to sync every connection."
        },
        provider: {
          type: "string",
          description: "The connection's provider from get_sync_status (for example simplefin). Needed when an id matches more than one connection."
        }
      }
    )
  end

  def call(params = {})
    connection_id = params["connection_id"].presence

    if connection_id
      # Only connections this user may manage (SyncHealth applies the same
      # rule as the connector pages), so an id from elsewhere is "not found".
      matches = SyncHealth.new(family, user: user).matching_connections(connection_id, provider: params["provider"].presence)
      return { success: false, error: "not_found", message: "Connection not found" } if matches.empty?
      if matches.many?
        return { success: false, error: "ambiguous", message: "Several connections have this id; pass provider (#{matches.map(&:provider).join(', ')})" }
      end

      connection = matches.first

      item = connection.item
      # As the connection's own Sync button does: providers that can be asked
      # to fetch from the bank first (Plaid) are asked.
      item.request_transactions_refresh_later if item.respond_to?(:request_transactions_refresh_later)
      sync = item.sync_later
      label = "#{connection.provider} connection '#{connection.name}'"
    else
      # As the "Sync all" button does.
      family.request_plaid_transactions_refreshes_later(source: self.class.name)
      sync = family.sync_later
      label = "all connections"
    end

    {
      success: true,
      queued: true,
      target: label,
      sync_id: sync.id,
      # sync_later reuses a pending or running sync from the last few minutes.
      coalesced: !sync.previously_new_record?,
      hint: "The sync runs in the background. Check get_sync_status in a few minutes."
    }
  end
end
