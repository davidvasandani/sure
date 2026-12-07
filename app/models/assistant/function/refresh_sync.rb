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
    unknown = params.keys.map(&:to_s) - %w[connection_id provider]
    if unknown.any?
      # A misspelled key must not fall through to a family-wide sync.
      return { success: false, error: "invalid_arguments", message: "Unknown argument(s): #{unknown.join(', ')}" }
    end

    # null counts as omitted; an empty string or a provider on its own is a
    # mistake, never a request to sync everything.
    connection_id = params["connection_id"].presence
    provider_given = !params["provider"].nil?
    if connection_id.nil? && (!params["connection_id"].nil? || provider_given)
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
        # Reuse the running import, but still ask the bank for fresh data
        # where the provider can (Plaid; cooldown-protected, and it schedules
        # its own follow-up when data arrives).
        item.request_transactions_refresh_later if item.respond_to?(:request_transactions_refresh_later)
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
      if (live = live_sync(family))
        return sync_result(live, "all connections", coalesced: true)
      end

      # A family sync fans out to every connection; while one connection's
      # import is still running it would start that import twice. Say so
      # rather than report one connection's sync as everyone's.
      # Every connection the family sync would fan out to, not only the ones
      # this user manages; one they cannot manage is not named.
      if (busy = live_connection_sync)
        connection = busy[:connection]
        visible = SyncHealth.manageable?(connection.item, user)
        return {
          success: false,
          error: "busy",
          message: "#{visible ? "#{connection.provider} connection '#{connection.name}'" : 'A connection'} is still syncing. " \
            "Try again when it finishes, or refresh other connections one by one.",
          sync_id: (busy[:sync].id if visible)
        }.compact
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
      SyncHealth.new(family).connections.filter_map do |connection|
        sync = live_sync(connection.item)
        { connection: connection, sync: sync } if sync
      end.max_by { |entry| entry[:sync].created_at }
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
