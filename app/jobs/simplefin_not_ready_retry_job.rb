# Syncs a SimpleFIN connection again a while after the Bridge kept answering
# "Response not ready yet." past Provider::Simplefin's redirect budget.
#
# The Bridge keeps preparing the response after the client gives up, and a
# later request gets it at once (seen 2026-12-09: the nightly sync ran out of
# hops after ~4 minutes; a sync 50 minutes later completed in 2 seconds).
# One delayed request is far cheaper against the Bridge's ~24 requests/day
# guidance than more back-to-back hops, and without it the connection waits
# a whole day for the next nightly sync.
#
# Bounded by the sync records themselves: at most MAX_RETRIES not-ready
# failures within WINDOW schedule a retry, so a Bridge that stays unready
# does not turn into a loop.
class SimplefinNotReadyRetryJob < ApplicationJob
  queue_as :high_priority

  NOT_READY_ERROR_PREFIX = "SimpleFIN is still preparing your data"
  BASE_DELAY = 30.minutes
  MAX_RETRIES = 2
  WINDOW = 3.hours

  # Called by the importer when a fetch ends in :not_ready, before the failed
  # sync records its error (so that failure is not counted yet).
  def self.schedule_after(simplefin_item, now: Time.current)
    earlier = recent_not_ready_failures(simplefin_item, now:)
    return false if earlier >= MAX_RETRIES
    # One sync can hit :not_ready twice (discovery falls back to a second
    # fetch); reserve the retry atomically so it is scheduled once.
    return false unless Rails.cache.write(reservation_key(simplefin_item), now.iso8601, expires_in: BASE_DELAY, unless_exist: true)

    wait = BASE_DELAY * (earlier + 1)
    set(wait: wait).perform_later(simplefin_item, not_ready_at: now.iso8601)
    Rails.logger.info("SimpleFin: bridge not ready; retrying item #{simplefin_item.id} in #{wait.inspect}")
    true
  end

  def self.reservation_key(simplefin_item)
    "simplefin:not_ready_retry:#{simplefin_item.id}"
  end

  def self.recent_not_ready_failures(simplefin_item, now: Time.current)
    simplefin_item.syncs.where(status: "failed")
      .where("syncs.created_at > ?", now - WINDOW)
      .where("syncs.error LIKE ?", "#{NOT_READY_ERROR_PREFIX}%")
      .count
  end

  def perform(simplefin_item, not_ready_at:)
    return if simplefin_item.scheduled_for_deletion?

    # Someone (or the schedule) already synced successfully since: nothing to do.
    since = Time.iso8601(not_ready_at)
    return if simplefin_item.syncs.where(status: "completed").where("syncs.completed_at > ?", since).exists?

    simplefin_item.sync_later
  end
end
