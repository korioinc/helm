<clickhouse>
    <!-- The operator owns the default cluster, Keeper identity and shard/replica macros. -->
    <remote_servers>
        {{- $shards := int (default 1 .Values.clickhouse.shards) }}
        {{- $aliases := list "posthog" "posthog_single_shard" "posthog_migrations" "posthog_writable" "posthog_primary_replica" "ai_events" "aux" "ops" "sessions" "logs" "metrics" "events" }}
        {{- range $alias := $aliases }}
            {{- $shardCount := 1 }}
            {{- if has $alias (list "posthog" "posthog_migrations" "posthog_writable" "posthog_primary_replica" "events") }}{{ $shardCount = $shards }}{{ end }}
            {{- $replicas := int (default 1 $.Values.clickhouse.replicas) }}
            {{- if eq $alias "posthog_primary_replica" }}{{ $replicas = 1 }}{{ end }}
        <{{ $alias }}>
            <secret from_env="CLICKHOUSE_CLUSTER_SECRET" hide_in_preprocessed="true"/>
            {{- range $shard := until $shardCount }}
            <shard>
                <internal_replication>true</internal_replication>
                {{- range $replica := until $replicas }}
                <replica>
                    <host>{{ include "posthog.clickhouseHost" (dict "root" $ "shard" $shard "replica" $replica) }}</host>
                    <port>9001</port>
                </replica>
                {{- end }}
            </shard>
            {{- end }}
        </{{ $alias }}>
        {{- end }}
    </remote_servers>
    <named_collections>
        {{- range (include "posthog.clickhouseKafkaCollections" . | fromJsonArray) }}
        <{{ . }}>
            <kafka_broker_list from_env="KAFKA_HOSTS"/>
            <kafka>
                <fetch_message_max_bytes>10485760</fetch_message_max_bytes>
                <message_max_bytes>10485760</message_max_bytes>
            </kafka>
        </{{ . }}>
        {{- end }}
    </named_collections>
    <macros>
        {{- if gt $shards 1 }}
        <!-- Some non-sharded ReplicatedMergeTree tables use {replica} without {shard}. -->
        <replica replace="replace" incl="posthog_replica_name"/>
        {{- end }}
        <hostClusterType>online</hostClusterType>
        <hostClusterRole>data</hostClusterRole>
    </macros>
</clickhouse>
