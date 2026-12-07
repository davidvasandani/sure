class Assistant::Function::RefreshSync < Assistant::Function
  class << self
    def name
      "refresh_sync"
    end

    def description
      <<~INSTRUCTIONS
        Use this to queue a sync that fetches new transactions and balances
        from the user's connected institutions.

        Pass `connection_id` (an id from get_sync_status) to sync one
        connection; omit it to sync everything, as the app's "Sync" button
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
        }
      }
    )
  end

  def call(params = {})
    connection_id = params["connection_id"].presence

    target, label =
      if connection_id
        connection = SyncHealth.new(family).find_connection(connection_id)
        return { success: false, error: "not_found", message: "Connection not found" } unless connection

        [ connection.item, "#{connection.provider} connection '#{connection.name}'" ]
      else
        [ family, "all connections" ]
      end

    existing = target.syncs.visible.first
    sync = target.sync_later

    {
      success: true,
      queued: true,
      target: label,
      sync_id: sync.id,
      coalesced: existing.present? && existing.id == sync.id,
      hint: "The sync runs in the background. Check get_sync_status in a few minutes."
    }
  end
end
