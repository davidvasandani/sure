require "test_helper"

class SimplefinNotReadyRetryJobTest < ActiveJob::TestCase
  setup do
    @cache = ActiveSupport::Cache::MemoryStore.new
    Rails.stubs(:cache).returns(@cache)
    @family = families(:dylan_family)
    @item = SimplefinItem.create!(family: @family, name: "SimpleFIN", access_url: "https://example.com/access")
  end

  def not_ready_failure(at)
    @item.syncs.create!(status: "failed", created_at: at, failed_at: at,
      error: "SimpleFIN is still preparing your data (it kept asking to retry). Try syncing again in a few minutes.")
  end

  test "schedules a delayed sync after the first not-ready failure" do
    assert_enqueued_with(job: SimplefinNotReadyRetryJob) do
      assert SimplefinNotReadyRetryJob.schedule_after(@item)
    end
    job = enqueued_jobs.last
    assert_in_delta SimplefinNotReadyRetryJob::BASE_DELAY.from_now.to_f, job[:at].to_f, 5
  end

  test "backs off, then stops after the retry budget" do
    not_ready_failure(30.minutes.ago)
    @cache.clear
    assert SimplefinNotReadyRetryJob.schedule_after(@item)
    assert_in_delta (SimplefinNotReadyRetryJob::BASE_DELAY * 2).from_now.to_f, enqueued_jobs.last[:at].to_f, 5

    not_ready_failure(10.minutes.ago)
    @cache.clear
    assert_no_enqueued_jobs(only: SimplefinNotReadyRetryJob) do
      assert_not SimplefinNotReadyRetryJob.schedule_after(@item)
    end
  end

  test "a second not-ready in the same sync does not schedule twice" do
    assert SimplefinNotReadyRetryJob.schedule_after(@item)
    assert_no_enqueued_jobs(only: SimplefinNotReadyRetryJob) do
      assert_not SimplefinNotReadyRetryJob.schedule_after(@item)
    end
  end

  test "the retry does nothing after a sync queued earlier completed later" do
    failed_at = 30.minutes.ago
    @item.syncs.create!(status: "completed", created_at: 40.minutes.ago, completed_at: 5.minutes.ago)

    assert_no_difference -> { @item.syncs.count } do
      SimplefinNotReadyRetryJob.perform_now(@item, not_ready_at: failed_at.iso8601)
    end
  end

  test "old not-ready failures do not use up the budget" do
    not_ready_failure(5.hours.ago)
    not_ready_failure(4.hours.ago)

    assert SimplefinNotReadyRetryJob.schedule_after(@item)
  end

  test "other failures do not count" do
    @item.syncs.create!(status: "failed", created_at: 10.minutes.ago, error: "Failed to fetch accounts: 500")
    @item.syncs.create!(status: "failed", created_at: 5.minutes.ago, error: "Network error after 3 retries")

    assert SimplefinNotReadyRetryJob.schedule_after(@item)
  end

  test "the retry syncs the connection" do
    assert_difference -> { @item.syncs.count }, 1 do
      SimplefinNotReadyRetryJob.perform_now(@item, not_ready_at: 1.minute.ago.iso8601)
    end
  end

  test "the retry does nothing after a later successful sync" do
    failed_at = 30.minutes.ago
    @item.syncs.create!(status: "completed", created_at: 10.minutes.ago, completed_at: 9.minutes.ago)

    assert_no_difference -> { @item.syncs.count } do
      SimplefinNotReadyRetryJob.perform_now(@item, not_ready_at: failed_at.iso8601)
    end
  end

  test "the retry does nothing for a connection being deleted" do
    @item.update_columns(scheduled_for_deletion: true)

    assert_no_difference -> { Sync.count } do
      SimplefinNotReadyRetryJob.perform_now(@item, not_ready_at: 1.minute.ago.iso8601)
    end
  end

  test "the importer schedules a retry when the bridge stays not ready" do
    provider = mock("simplefin_provider")
    provider.stubs(:get_accounts).raises(Provider::Simplefin::SimplefinError.new("SimpleFIN is still preparing your data", :not_ready))
    importer = SimplefinItem::Importer.new(@item, simplefin_provider: provider)

    assert_enqueued_with(job: SimplefinNotReadyRetryJob) do
      assert_raises(Provider::Simplefin::SimplefinError) { importer.send(:fetch_accounts_data, start_date: 1.day.ago) }
    end
  end
end
