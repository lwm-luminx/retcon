# frozen_string_literal: true

module Retcon
  # Edges as versioned rows: semantic triples (subject, predicate, object) whose identity is the triple, kept unique
  # by an index. Removing an edge tombstones it like any record; linking the same triple again revives that row, with
  # its id and its whole history, instead of starting a new one.
  #
  #   class EntityLink < ApplicationRecord
  #     include Retcon::Edge
  #     retcon_triple subject: %i[item_type item_id], predicate: :predicate, object: %i[target_type target_id],
  #                   discriminator: :slot                 # optional: lets one triple appear more than once
  #   end
  #
  #   EntityLink.link!(episode, :recorded_at, event, status: 'linked')   # creates, updates or revives
  #   EntityLink.unlink!(episode, :recorded_at, event)                   # tombstones
  #
  # Because removed edges leave the live table, graph_query (and any other reader) walks only live edges.
  module Edge
    extend ActiveSupport::Concern

    included do
      include Retcon::Model
    end

    class_methods do
      # Names the columns that hold the subject, predicate and object. A polymorphic end is [type_column, id_column];
      # a plain end is an id column (its records' class is then taken as given).
      def retcon_triple(subject:, predicate:, object:, discriminator: nil)
        @retcon_triple = { subject: Array(subject).map(&:to_s), predicate: predicate.to_s,
                           object: Array(object).map(&:to_s), discriminator: discriminator&.to_s }
      end

      def retcon_triple_columns
        @retcon_triple or raise Error, "#{name} has no retcon_triple"
      end

      # The identifying attributes of a triple: { 'item_type' => 'MediaEpisode', 'item_id' => ..., ... }.
      def retcon_identity(subject, predicate, object, discriminator: nil)
        edges(subject, predicate, discriminator:).identity(object)
      end

      def edges(subject, predicate, discriminator: nil, to: nil)
        EdgeSet.new(self, subject, predicate, discriminator:, to:)
      end

      def link!(subject, predicate, object, attributes = nil, discriminator: nil, **fields)
        edges(subject, predicate, discriminator:).add!(object, attributes || fields)
      end
      alias_method :add_edge!, :link!

      def unlink!(subject, predicate, object, discriminator: nil)
        edges(subject, predicate, discriminator:).remove!(object)
      end
      alias_method :remove_edge!, :unlink!

      def set_edges!(subject, predicate, objects, discriminator: nil, to: nil)
        edges(subject, predicate, discriminator:, to:).replace!(objects)
      end
    end
  end
end
