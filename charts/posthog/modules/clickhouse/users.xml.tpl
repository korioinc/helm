{{- $mem := include "posthog.clickhouseMemory" . | fromJson -}}
<clickhouse>
    <profiles>
        <default>
            <!-- Never export secrets in application queries. -->
            <format_display_secrets_in_show_and_select>0</format_display_secrets_in_show_and_select>
            <!-- Single-query memory cap and external spill thresholds scaled to pod memory limit. -->
            <max_memory_usage>{{ $mem.maxMemoryUsage }}</max_memory_usage>
            {{- if gt (int64 $mem.maxBytesBeforeExternalGroupBy) 0 }}
            <max_bytes_before_external_group_by>{{ $mem.maxBytesBeforeExternalGroupBy }}</max_bytes_before_external_group_by>
            {{- end }}
            {{- if gt (int64 $mem.maxBytesBeforeExternalSort) 0 }}
            <max_bytes_before_external_sort>{{ $mem.maxBytesBeforeExternalSort }}</max_bytes_before_external_sort>
            {{- end }}
            <load_balancing>random</load_balancing>
            <allow_nondeterministic_mutations>1</allow_nondeterministic_mutations>
            <compatibility>26.9</compatibility>
            <!-- Keep synchronous mark loading, LZ4 responses for Rust clickhouse clients, and server credentials for keyless s3() queries under 26.9. -->
            <load_marks_asynchronously>0</load_marks_asynchronously>
            <network_compression_method>LZ4</network_compression_method>
            <s3_allow_server_credentials_in_user_queries>1</s3_allow_server_credentials_in_user_queries>
            <!-- Local warehouse URLs redirect from HTTP to HTTPS. Native Delta follows redirects. -->
            <allow_delta_kernel_rs>{{ ternary "1" "0" (.Values.clickhouse.deltaKernelEnabled | default false) }}</allow_delta_kernel_rs>
            <optimize_rewrite_has_to_in>0</optimize_rewrite_has_to_in>
            <optimize_const_name_size>65536</optimize_const_name_size>
            <enable_materialized_cte>1</enable_materialized_cte>
            <async_insert>0</async_insert>
            <optimize_empty_string_comparisons>0</optimize_empty_string_comparisons>
            <distributed_product_mode>global</distributed_product_mode>
            <enable_parallel_replicas>0</enable_parallel_replicas>
            <max_parallel_replicas>1</max_parallel_replicas>
            <allow_suspicious_low_cardinality_types>1</allow_suspicious_low_cardinality_types>
            <insert_distributed_sync>1</insert_distributed_sync>
            <throw_on_max_partitions_per_insert_block>false</throw_on_max_partitions_per_insert_block>
            <input_format_try_infer_dates>0</input_format_try_infer_dates>
            <input_format_try_infer_datetimes>0</input_format_try_infer_datetimes>
            <type_json_skip_duplicated_paths>1</type_json_skip_duplicated_paths>
            <json_type_escape_dots_in_keys>1</json_type_escape_dots_in_keys>
        </default>
        <readonly>
            <profile>default</profile>
            <readonly>1</readonly>
            <format_display_secrets_in_show_and_select>0</format_display_secrets_in_show_and_select>
        </readonly>
        <billing>
            <profile>default</profile>
            <readonly>2</readonly>
            <format_display_secrets_in_show_and_select>0</format_display_secrets_in_show_and_select>
        </billing>
        <api>
            <profile>default</profile>
        </api>
        <app>
            <profile>default</profile>
        </app>
        <signals>
            <profile>default</profile>
            <readonly>2</readonly>
            <format_display_secrets_in_show_and_select>0</format_display_secrets_in_show_and_select>
        </signals>
        <dict_reader>
            <profile>default</profile>
            <readonly>2</readonly>
            <format_display_secrets_in_show_and_select>0</format_display_secrets_in_show_and_select>
        </dict_reader>
    </profiles>
    <users>
        <default>
            <networks replace="replace">
                <ip>127.0.0.1</ip>
                <ip>::1</ip>
            </networks>
            <access_management>0</access_management>
            <named_collection_control>0</named_collection_control>
            <show_named_collections_secrets>0</show_named_collections_secrets>
            <grants replace="replace">
                <query>GRANT ALL ON *.* WITH GRANT OPTION</query>
                <query>REVOKE displaySecretsInShowAndSelect ON *.*</query>
            </grants>
        </default>
        <api>
            <password from_env="CLICKHOUSE_API_PASSWORD" hide_in_preprocessed="true" />
            <networks><ip>::/0</ip></networks>
            <profile>api</profile>
            <quota>default</quota>
            <grants>
                {{- include "posthog.clickhouseApplicationGrantQueries" . | nindent 16 }}
            </grants>
        </api>
        <app>
            <password from_env="CLICKHOUSE_APP_PASSWORD" hide_in_preprocessed="true" />
            <networks><ip>::/0</ip></networks>
            <profile>app</profile>
            <quota>default</quota>
            <grants>
                {{- include "posthog.clickhouseApplicationGrantQueries" . | nindent 16 }}
                {{- range (include "posthog.clickhouseKafkaCollections" . | fromJsonArray) }}
                <query>GRANT NAMED COLLECTION ON {{ . }}</query>
                {{- end }}
            </grants>
        </app>
        <billing>
            <password from_env="CLICKHOUSE_BILLING_PASSWORD" hide_in_preprocessed="true" />
            <networks><ip>::/0</ip></networks>
            <profile>billing</profile>
            <quota>default</quota>
            <access_management>0</access_management>
            <grants>
                {{- include "posthog.clickhouseReadonlySystemGrantQueries" . | nindent 16 }}
            </grants>
        </billing>
        <dict_reader>
            <password from_env="CLICKHOUSE_DICT_READER_PASSWORD" hide_in_preprocessed="true" />
            <networks><ip>::/0</ip></networks>
            <profile>dict_reader</profile>
            <quota>default</quota>
            <access_management>0</access_management>
            <grants>
                <query>GRANT SELECT ON default.*</query>
                <query>GRANT SELECT ON posthog.*</query>
                <query>GRANT SELECT ON posthog_test.*</query>
            </grants>
        </dict_reader>
        <signals>
            <password from_env="CLICKHOUSE_SIGNALS_PASSWORD" hide_in_preprocessed="true" />
            <networks><ip>::/0</ip></networks>
            <profile>signals</profile>
            <quota>default</quota>
            <access_management>0</access_management>
            <grants>
                {{- include "posthog.clickhouseReadonlySystemGrantQueries" . | nindent 16 }}
            </grants>
        </signals>
    </users>
    <quotas>
        <default>
            <interval>
                <duration>3600</duration>
                <queries>0</queries>
                <errors>0</errors>
                <result_rows>0</result_rows>
                <read_rows>0</read_rows>
                <execution_time>0</execution_time>
            </interval>
        </default>
    </quotas>
</clickhouse>
