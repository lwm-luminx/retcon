# typed: strong
# frozen_string_literal: true

# Stand-ins for the dependency constants rbi/retcon.rbi names, so Sorbet can check retcon's RBI on its own
# (bin/check-types). Apps get the real ones from their own gem RBIs (Tapioca).
module ActiveSupport
  module Concern; end
  class Duration; end
  class TimeWithZone; end
end

module ActiveRecord
  class Base; end
  class Migration; end

  module ConnectionAdapters
    class AbstractAdapter; end
  end
end
