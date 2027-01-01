# frozen_string_literal: true

# 日付をまたぐ呼び出しでは、直前と直後のどちらの日付で書かれてもよい。
# 見出しの role と、それに続く本文は同じ条件で照合する。
def with_dated_entries(text)
  before = Time.now.strftime("%Y-%m-%d")
  result = yield
  days = [before, Time.now.strftime("%Y-%m-%d")].uniq
  [result, days.map { |day| "### #{day} #{text}" }]
end
