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
    if connection_id.nil? && (params.key?("connection_id") || params["provider"].present?)
      return { success: false, error: "invalid_arguments", message: "Pass a connection_id (with its provider), or neither to sync everything" }
    end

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
      label = "#{connection.provider} connection '#{connection.name}'"
      return { success: false, error: "not_syncable", message: "This connection cannot sync until it is reconnected in Settings" } unless item.class.syncable.exists?(item.id)
      if (live = live_sync(item))
        return sync_result(live, label, coalesced: true)
      end
      if item.respond_to?(:sync_later_with_provider_refresh)
        # Exactly what the connection's own Sync button does (Plaid: ask the
        # bank for fresh data, then sync with a follow-up if one is running).
        before = item.syncs.visible.ordered.first
        item.sync_later_with_provider_refresh
        sync = item.syncs.ordered.first
        return sync_result(sync, label, coalesced: before.present? && before.id == sync.id)
      end

      sync = item.sync_later
    else
      # A family sync fans out to every connection, so any import still
      # running (family-wide or one connection's) is reused rather than
      # started twice.
      if (live = live_sync(family) || live_connection_sync)
        return sync_result(live, "all connections", coalesced: true)
      end

      # As the "Sync all" button does.
      family.request_plaid_transactions_refreshes_later(source: self.class.name)
      sync = family.sync_later
      label = "all connections"
    end

    # sync_later reuses a pending or running sync from the last few minutes.
    sync_result(sync, label, coalesced: !sync.previously_new_record?)
  end

  private
    # sync_later only reuses a sync from the last five minutes, but a SimpleFIN
    # import waiting out "not ready" answers can run longer. Reuse any sync
    # still live (SyncHealth::LIVE_SYNC_WINDOW), so a refresh never runs a
    # second import against the same provider quota.
    def live_sync(target)
      SyncHealth.live_syncs(target.syncs).ordered.first
    end

    def live_connection_sync
      SyncHealth.new(family, user: user).connections.filter_map { |c| live_sync(c.item) }.max_by(&:created_at)
    end

    def sync_result(sync, label, coalesced:)
      {
        success: true,
        queued: true,
        target: label,
        sync_id: sync.id,
        coalesced: coalesced,
        hint: "The sync runs in the background. Check get_sync_status in a few minutes."
      }
    end
end
