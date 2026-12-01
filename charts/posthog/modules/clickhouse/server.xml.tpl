{{- $mem := include "posthog.clickhouseMemory" . | fromJson -}}
{{- $s := .Values.clickhouse.settings -}}
{{- $ttl := int (include "posthog.intDefault" (dict "value" $s.systemLogTtlDays "default" 7)) -}}
{{- $bgPool := int (include "posthog.intDefault" (dict "value" $s.backgroundPoolSize "default" 8)) -}}
{{- $whS3 := include "posthog.clickhouseWarehouseS3" . | fromJson -}}
{{- $hasWh := hasKey $whS3 "WAREHOUSE_CLICKHOUSE_S3_ENDPOINT" -}}
{{- $hasStaticCreds := or (hasKey $whS3 "WAREHOUSE_CLICKHOUSE_S3_ACCESS_KEY_ID") (hasKey $whS3 "WAREHOUSE_CLICKHOUSE_S3_SECRET_ACCESS_KEY") -}}
{{- $s3EnvCreds := $s.s3UseEnvironmentCredentials | default false -}}
<clickhouse>
    {{- if or $hasWh $s3EnvCreds }}
    <s3>
        {{- if $s3EnvCreds }}
        <use_environment_credentials>true</use_environment_credentials>
        {{- end }}
        {{- if $hasWh }}
        <!-- Only this URL prefix receives the warehouse credentials (bound via non-SDK env names to preserve global IRSA/AWS SDK credentials). -->
        <warehouse>
            <endpoint from_env="WAREHOUSE_CLICKHOUSE_S3_ENDPOINT" />
            {{- if hasKey $whS3 "WAREHOUSE_CLICKHOUSE_S3_REGION" }}
            <region from_env="WAREHOUSE_CLICKHOUSE_S3_REGION" />
            {{- end }}
            {{- if hasKey $whS3 "WAREHOUSE_CLICKHOUSE_S3_ACCESS_KEY_ID" }}
            <access_key_id from_env="WAREHOUSE_CLICKHOUSE_S3_ACCESS_KEY_ID" hide_in_preprocessed="true" />
            {{- end }}
            {{- if hasKey $whS3 "WAREHOUSE_CLICKHOUSE_S3_SECRET_ACCESS_KEY" }}
            <secret_access_key from_env="WAREHOUSE_CLICKHOUSE_S3_SECRET_ACCESS_KEY" hide_in_preprocessed="true" />
            {{- end }}
            {{- if hasKey $whS3 "WAREHOUSE_CLICKHOUSE_S3_SESSION_TOKEN" }}
            <session_token from_env="WAREHOUSE_CLICKHOUSE_S3_SESSION_TOKEN" hide_in_preprocessed="true" />
            {{- end }}
            <use_environment_credentials>{{ ternary "false" (ternary "true" "false" $s3EnvCreds) $hasStaticCreds }}</use_environment_credentials>
        </warehouse>
        {{- end }}
    </s3>
    {{- end }}
    <max_connections>4096</max_connections>
    <keep_alive_timeout>3</keep_alive_timeout>
    <max_concurrent_queries>{{ include "posthog.intDefault" (dict "value" $s.maxConcurrentQueries "default" 200) }}</max_concurrent_queries>
    <max_server_memory_usage>0</max_server_memory_usage>
    <max_server_memory_usage_to_ram_ratio>{{ $mem.maxServerMemoryUsageToRamRatio }}</max_server_memory_usage_to_ram_ratio>
    <background_message_broker_schedule_pool_size>128</background_message_broker_schedule_pool_size>
    <max_thread_pool_size>10000</max_thread_pool_size>
    <background_pool_size>{{ $bgPool }}</background_pool_size>
    <background_merges_mutations_concurrency_ratio>2</background_merges_mutations_concurrency_ratio>
    <total_memory_profiler_step>4194304</total_memory_profiler_step>
    <total_memory_tracker_sample_probability>0</total_memory_tracker_sample_probability>
    <uncompressed_cache_size>{{ $mem.uncompressedCacheSize }}</uncompressed_cache_size>
    <mark_cache_size>{{ $mem.markCacheSize }}</mark_cache_size>
    <mmap_cache_size>1000</mmap_cache_size>
    <compiled_expression_cache_size>134217728</compiled_expression_cache_size>
    <compiled_expression_cache_elements_size>10000</compiled_expression_cache_elements_size>
    <default_profile>default</default_profile>
    <mlock_executable>false</mlock_executable>
    <remap_executable>false</remap_executable>
    {{- $allowHosts := include "posthog.clickhouseRemoteUrlAllowHosts" . | fromJsonArray -}}
    {{- if $allowHosts }}
    <remote_url_allow_hosts>
        {{- range $allowHosts }}
        <host_regexp>{{ . | replace "&" "&amp;" | replace "<" "&lt;" | replace ">" "&gt;" }}</host_regexp>
        {{- end }}
    </remote_url_allow_hosts>
    {{- else }}
    <remote_url_allow_hosts />
    {{- end }}
    <builtin_dictionaries_reload_interval>3600</builtin_dictionaries_reload_interval>
    <max_session_timeout>3600</max_session_timeout>
    <default_session_timeout>60</default_session_timeout>
    {{- range $spec := list (dict "name" "query_log" "flushOnCrash" "true") (dict "name" "query_thread_log" "flushOnCrash" "false") }}
    <{{ $spec.name }}>
        <database>system</database>
        <table>{{ $spec.name }}</table>
        <partition_by>toYYYYMMDD(event_date)</partition_by>
        <flush_interval_milliseconds>7500</flush_interval_milliseconds>
        <max_size_rows>8388608</max_size_rows>
        <reserved_size_rows>8192</reserved_size_rows>
        <buffer_size_rows_flush_threshold>524288</buffer_size_rows_flush_threshold>
        <flush_on_crash>{{ $spec.flushOnCrash }}</flush_on_crash>
        <ttl>event_date + INTERVAL {{ $ttl }} DAY</ttl>
        <ttl_only_drop_parts>1</ttl_only_drop_parts>
    </{{ $spec.name }}>
    {{- end }}
    <text_log>
        <database>system</database>
        <table>text_log</table>
        <partition_by>toYYYYMMDD(event_date)</partition_by>
        <flush_interval_milliseconds>7500</flush_interval_milliseconds>
        <level>{{ default "warning" (trim (toString ($s.textLogLevel | default ""))) }}</level>
        <ttl>event_date + INTERVAL {{ $ttl }} DAY</ttl>
        <ttl_only_drop_parts>1</ttl_only_drop_parts>
    </text_log>
    <asynchronous_metric_log>
        <database>system</database>
        <table>asynchronous_metric_log</table>
        <partition_by>toYYYYMMDD(event_date)</partition_by>
        <flush_interval_milliseconds>7000</flush_interval_milliseconds>
        <ttl>event_date + INTERVAL {{ $ttl }} DAY</ttl>
        <ttl_only_drop_parts>1</ttl_only_drop_parts>
    </asynchronous_metric_log>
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
    <crash_log>
        <database>system</database>
        <table>crash_log</table>
        <partition_by>toYYYYMMDD(event_date)</partition_by>
        <flush_interval_milliseconds>1000</flush_interval_milliseconds>
        <max_size_rows>1024</max_size_rows>
        <reserved_size_rows>1024</reserved_size_rows>
        <buffer_size_rows_flush_threshold>512</buffer_size_rows_flush_threshold>
        <flush_on_crash>true</flush_on_crash>
        <ttl>event_date + INTERVAL {{ $ttl }} DAY</ttl>
        <ttl_only_drop_parts>1</ttl_only_drop_parts>
    </crash_log>
    <background_schedule_pool_log>
        <database>system</database>
        <table>background_schedule_pool_log</table>
        <partition_by>toYYYYMMDD(event_date)</partition_by>
        <flush_interval_milliseconds>7500</flush_interval_milliseconds>
        <duration_threshold_milliseconds>30</duration_threshold_milliseconds>
        <ttl>event_date + INTERVAL {{ $ttl }} DAY</ttl>
        <ttl_only_drop_parts>1</ttl_only_drop_parts>
    </background_schedule_pool_log>
    {{- range $name := list "metric_log" "query_metric_log" "instrumentation_trace_log" }}
    <{{ $name }}>
        <database>system</database>
        <table>{{ $name }}</table>
        <partition_by>toYYYYMMDD(event_date)</partition_by>
        <flush_interval_milliseconds>7500</flush_interval_milliseconds>
        <collect_interval_milliseconds>1000</collect_interval_milliseconds>
        <ttl>event_date + INTERVAL {{ $ttl }} DAY</ttl>
        <ttl_only_drop_parts>1</ttl_only_drop_parts>
    </{{ $name }}>
    {{- end }}
    {{- range $name := list "query_views_log" "session_log" "backup_log" "part_log" "trace_log" "error_log" "s3queue_log" }}
    <{{ $name }}>
        <database>system</database>
        <table>{{ $name }}</table>
        <partition_by>toYYYYMMDD(event_date)</partition_by>
        <flush_interval_milliseconds>7500</flush_interval_milliseconds>
        <ttl>event_date + INTERVAL {{ $ttl }} DAY</ttl>
        <ttl_only_drop_parts>1</ttl_only_drop_parts>
    </{{ $name }}>
    {{- end }}
    {{- range $name := list "delta_lake_metadata_log" "iceberg_metadata_log" }}
    <{{ $name }}>
        <database>system</database>
        <table>{{ $name }}</table>
        <partition_by>toYYYYMMDD(event_date)</partition_by>
        <flush_interval_milliseconds>2000</flush_interval_milliseconds>
        <ttl>event_date + INTERVAL {{ $ttl }} DAY</ttl>
        <ttl_only_drop_parts>1</ttl_only_drop_parts>
    </{{ $name }}>
    {{- end }}
    <top_level_domains_lists />
    <dictionaries_config>*_dictionary.xml</dictionaries_config>
    <user_defined_executable_functions_config>/etc/clickhouse-server/functions/*_function.xml</user_defined_executable_functions_config>
    <format_schema_path>/var/lib/clickhouse/format_schemas/</format_schema_path>
    <query_masking_rules>
        <rule>
            <name>hide encrypt/decrypt arguments</name>
            <regexp>((?:aes_)?(?:encrypt|decrypt)(?:_mysql)?)\s*\(\s*(?:'(?:\\'|.)+'|.*?)\s*\)</regexp>
            <replace>\1(???)</replace>
        </rule>
    </query_masking_rules>
    {{- $freeEntries := min 2 (max 0 (sub $bgPool 1)) }}
    {{- $lowerMergeEntries := min 8 (max 0 (sub (mul $bgPool 2) 1)) }}
    <merge_tree>
        <max_bytes_to_merge_at_max_space_in_pool>{{ include "posthog.intDefault" (dict "value" $s.maxBytesToMergeAtMaxSpaceInPool "default" 8589934592) }}</max_bytes_to_merge_at_max_space_in_pool>
        <number_of_free_entries_in_pool_to_execute_mutation>{{ $freeEntries }}</number_of_free_entries_in_pool_to_execute_mutation>
        <number_of_free_entries_in_pool_to_execute_optimize_entire_partition>{{ $freeEntries }}</number_of_free_entries_in_pool_to_execute_optimize_entire_partition>
        <number_of_free_entries_in_pool_to_lower_max_size_of_merge>{{ $lowerMergeEntries }}</number_of_free_entries_in_pool_to_lower_max_size_of_merge>
        <!-- Compatibility 26.7+ rejects AggregatingMergeTree tables with plain columns outside the sorting key (e.g. service_name on OTel tables). -->
        <allow_dimensions_outside_sorting_key>1</allow_dimensions_outside_sorting_key>
    </merge_tree>
    <kafka>
        <fetch_message_max_bytes>10485760</fetch_message_max_bytes>
        <message_max_bytes>10485760</message_max_bytes>
    </kafka>
</clickhouse>
