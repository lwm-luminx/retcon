# frozen_string_literal: true

module Retcon
  # A live view of one outgoing predicate. Membership uses the cast target columns, never the link row id.
  class EdgeSet
    def initialize(model, subject, predicate, discriminator: nil, to: nil)
      @model = model
      cols = model.retcon_triple_columns
      @columns = cols[:object]
      raise ArgumentError, 'to: requires a polymorphic target' if to && @columns.size != 2

      @target_type = to&.polymorphic_name
      @scope = edge_end(cols[:subject], subject)
      @scope[cols[:predicate]] = model.type_for_attribute(cols[:predicate]).cast(predicate.to_s)
      if (column = cols[:discriminator])
        @scope[column] = model.type_for_attribute(column).cast(discriminator)
      elsif !discriminator.nil?
        raise ArgumentError, 'no discriminator declared'
      end
    end

    def identity(object) = @scope.merge(target(object))

    def add!(object, attributes = {})
      attrs = identity(object)
      Context.implicit do
        lock_set
        write_edge(attrs, attributes, @model.unscoped.find_by(attrs))
      end
    end

    def remove!(object)
      attrs = identity(object)
      @model.transaction do
        lock_set
        @model.unscoped.find_by(attrs)&.destroy!
      end
    end

    def replace!(objects) = change(objects) { |_, given| given }
    def union!(objects) = change(objects) { |current, given| current | given }
    def intersection!(objects) = change(objects) { |current, given| current & given }
    def difference!(objects) = change(objects) { |current, given| current - given }
    def symmetric_difference!(objects) = change(objects) { |current, given| current ^ given }
    def clear! = replace!([])

    def include?(object) = @model.unscoped.exists?(identity(object))
    def subset?(objects) = members.subset?(targets(objects))
    def proper_subset?(objects) = members.proper_subset?(targets(objects))
    def superset?(objects) = members.superset?(targets(objects))
    def proper_superset?(objects) = members.proper_superset?(targets(objects))
    def disjoint?(objects) = members.disjoint?(targets(objects))
    def intersect?(objects) = members.intersect?(targets(objects))
    def same_members?(objects) = members == targets(objects)

    protected

    attr_reader :model

    def members
      rows.select(*@columns).to_set { |record| record.attributes.slice(*@columns) }
    end

    private

    def rows
      relation = @model.unscoped.where(@scope)
      @target_type ? relation.where(@columns.first => @target_type) : relation
    end

    def target(object)
      check_type(edge_end(@columns, object))
    end

    def check_type(attrs)
      raise ArgumentError, 'target does not match to:' if @target_type && attrs[@columns.first] != @target_type

      attrs
    end

    def targets(objects)
      if objects.is_a?(EdgeSet)
        raise ArgumentError, 'edge sets must use the same model' unless objects.model == @model

        return objects.members.each { |attrs| check_type(attrs) }
      end
      unless objects.is_a?(Enumerable) && !objects.is_a?(Hash)
        raise ArgumentError, 'pass a collection of targets, or [] to clear'
      end

      objects.to_set { |object| target(object) }
    end

    def change(objects)
      Context.implicit do
        lock_set
        given = targets(objects)
        live = rows.index_by { |record| record.attributes.slice(*@columns) }
        current = live.keys.to_set
        desired = yield(current, given)
        (current - desired).each { |key| live.fetch(key).destroy! }
        desired.map { |key| live[key] || write_edge(@scope.merge(key), {}, nil) }
      end
    end

    # Serialize edits even when no live edge exists to lock. Typed and untyped edits share this lock.
    def lock_set
      key = Digest::SHA256.digest(JSON.generate([@model.table_name, @scope])).unpack1('q>')
      @model.connection.execute("SELECT pg_advisory_xact_lock(#{key})")
    end

    def write_edge(attrs, attributes, record)
      unless record
        tomb = @model.retcon_history.tombstone_matching(attrs)
        record = tomb ? @model.retcon_revive!(tomb.record_id) : @model.new(attrs)
      end
      record.assign_attributes(attributes)
      unless attrs.all? { |key, value| record[key] == value }
        raise ArgumentError, 'edge attributes cannot change identity'
      end

      record.save! if record.new_record? || record.changed?
      record
    end

    def edge_end(columns, node)
      raise ArgumentError, 'pass one endpoint at a time' if node.is_a?(Enumerable)

      id = node.respond_to?(:id) ? node.id : node
      value = @model.type_for_attribute(columns.last).cast(id)
      raise ArgumentError, 'edge endpoints need an id' if value.nil?

      return { columns.last => value } if columns.size == 1
      raise ArgumentError, 'polymorphic endpoints need a record' unless node.class.respond_to?(:polymorphic_name)

      { columns.first => node.class.polymorphic_name, columns.last => value }
    end
  end
end
