{{- $mem := include "openpanel.clickhouseMemory" . | fromJson -}}
<clickhouse>
    <profiles>
        <default>
            <format_display_secrets_in_show_and_select>0</format_display_secrets_in_show_and_select>
            <max_memory_usage>{{ $mem.maxQuery }}</max_memory_usage>
            {{- if gt (int64 $mem.extGroup) 0 }}
            <max_bytes_before_external_group_by>{{ $mem.extGroup }}</max_bytes_before_external_group_by>
            {{- end }}
            {{- if gt (int64 $mem.extSort) 0 }}
            <max_bytes_before_external_sort>{{ $mem.extSort }}</max_bytes_before_external_sort>
            {{- end }}
            <log_queries>0</log_queries>
            <log_query_threads>0</log_query_threads>
            <load_balancing>random</load_balancing>
            <async_insert>0</async_insert>
            <distributed_product_mode>allow</distributed_product_mode>
            <insert_distributed_sync>1</insert_distributed_sync>
        </default>
        <readonly>
            <profile>default</profile>
            <readonly>1</readonly>
            <format_display_secrets_in_show_and_select>0</format_display_secrets_in_show_and_select>
        </readonly>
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
        <openpanel>
            <password from_env="CLICKHOUSE_PASSWORD" hide_in_preprocessed="true" />
            <networks><ip>::/0</ip></networks>
            <profile>default</profile>
            <quota>default</quota>
            <grants>
                <query>GRANT ALL ON *.*</query>
                <query>REVOKE ACCESS MANAGEMENT, NAMED COLLECTION ADMIN, SHOW NAMED COLLECTIONS SECRETS, displaySecretsInShowAndSelect ON *.*</query>
            </grants>
        </openpanel>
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
