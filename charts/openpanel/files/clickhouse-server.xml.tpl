{{- $mem := include "openpanel.clickhouseMemory" . | fromJson -}}
{{- $s := .Values.clickhouse.settings | default dict -}}
{{- $ttl := int ($s.systemLogTtlDays | default 7) -}}
{{- $bgPool := int ($s.backgroundPoolSize | default 16) -}}
{{- $bgRatio := max 2 (div (add 19 $bgPool) $bgPool) -}}
{{- $freeEntries := min 2 (max 0 (sub $bgPool 1)) -}}
{{- $lowerMergeEntries := min 8 (max 0 (sub (mul $bgPool 2) 1)) -}}
<clickhouse>
    <max_connections>4096</max_connections>
    <keep_alive_timeout>10</keep_alive_timeout>
    <max_concurrent_queries>{{ int ($s.maxConcurrentQueries | default 200) }}</max_concurrent_queries>
    <max_server_memory_usage>0</max_server_memory_usage>
    <max_server_memory_usage_to_ram_ratio>{{ $mem.ratio }}</max_server_memory_usage_to_ram_ratio>
    <max_thread_pool_size>10000</max_thread_pool_size>
    <background_pool_size>{{ $bgPool }}</background_pool_size>
    <background_merges_mutations_concurrency_ratio>{{ $bgRatio }}</background_merges_mutations_concurrency_ratio>
    <uncompressed_cache_size>{{ $mem.uncompressedCache }}</uncompressed_cache_size>
    <mark_cache_size>{{ $mem.markCache }}</mark_cache_size>
    <mmap_cache_size>1000</mmap_cache_size>
    <compiled_expression_cache_size>134217728</compiled_expression_cache_size>
    <compiled_expression_cache_elements_size>10000</compiled_expression_cache_elements_size>
    <default_profile>default</default_profile>
    <mlock_executable>false</mlock_executable>
    <remap_executable>false</remap_executable>
    <max_session_timeout>3600</max_session_timeout>
    <default_session_timeout>60</default_session_timeout>
    {{- range $spec := list (dict "name" "query_log" "flush" "true") (dict "name" "query_thread_log" "flush" "false") }}
    <{{ $spec.name }}>
        <database>system</database>
        <table>{{ $spec.name }}</table>
        <partition_by>toYYYYMMDD(event_date)</partition_by>
        <flush_interval_milliseconds>7500</flush_interval_milliseconds>
        <flush_on_crash>{{ $spec.flush }}</flush_on_crash>
        <ttl>event_date + INTERVAL {{ $ttl }} DAY</ttl>
        <ttl_only_drop_parts>1</ttl_only_drop_parts>
    </{{ $spec.name }}>
    {{- end }}
    <text_log>
        <database>system</database>
        <table>text_log</table>
        <partition_by>toYYYYMMDD(event_date)</partition_by>
        <flush_interval_milliseconds>7500</flush_interval_milliseconds>
        <level>{{ default "warning" $s.textLogLevel }}</level>
        <ttl>event_date + INTERVAL {{ $ttl }} DAY</ttl>
        <ttl_only_drop_parts>1</ttl_only_drop_parts>
    </text_log>
    <opentelemetry_span_log>
        <engine>
            ENGINE = MergeTree
            PARTITION BY toYYYYMMDD(finish_date)
            ORDER BY (finish_date, finish_time_us, trace_id)
            TTL finish_date + INTERVAL {{ $ttl }} DAY
            SETTINGS ttl_only_drop_parts = 1
        </engine>
        <database>system</database>
        <table>opentelemetry_span_log</table>
        <flush_interval_milliseconds>7500</flush_interval_milliseconds>
    </opentelemetry_span_log>
    {{- range $name := list "asynchronous_metric_log" "crash_log" "background_schedule_pool_log" "metric_log" "query_metric_log" "instrumentation_trace_log" "query_views_log" "session_log" "backup_log" "part_log" "trace_log" "error_log" }}
    <{{ $name }}>
        <database>system</database>
        <table>{{ $name }}</table>
        <partition_by>toYYYYMMDD(event_date)</partition_by>
        <flush_interval_milliseconds>7500</flush_interval_milliseconds>
        <ttl>event_date + INTERVAL {{ $ttl }} DAY</ttl>
        <ttl_only_drop_parts>1</ttl_only_drop_parts>
    </{{ $name }}>
    {{- end }}
    <merge_tree>
        <max_bytes_to_merge_at_max_space_in_pool>{{ int64 ($s.maxBytesToMergeAtMaxSpaceInPool | default 8589934592) }}</max_bytes_to_merge_at_max_space_in_pool>
        <number_of_free_entries_in_pool_to_execute_mutation>{{ $freeEntries }}</number_of_free_entries_in_pool_to_execute_mutation>
        <number_of_free_entries_in_pool_to_execute_optimize_entire_partition>{{ $freeEntries }}</number_of_free_entries_in_pool_to_execute_optimize_entire_partition>
        <number_of_free_entries_in_pool_to_lower_max_size_of_merge>{{ $lowerMergeEntries }}</number_of_free_entries_in_pool_to_lower_max_size_of_merge>
    </merge_tree>
</clickhouse>
