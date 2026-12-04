from django.db import migrations, models


def backfill_identity(apps, schema_editor):
    AuthState = apps.get_model('ui_automation', 'UiAuthState')
    # 同项目同名登录态无法判断是否是同一个逻辑登录态，跳过回填，避免误映射
    ambiguous = set(
        AuthState.objects
        .values('env_config__project_id', 'name')
        .annotate(count=models.Count('id'))
        .filter(count__gt=1)
        .values_list('env_config__project_id', 'name')
    )
    for auth in AuthState.objects.filter(identity='').iterator():
        key = (auth.env_config.project_id, auth.name)
        if key in ambiguous:
            continue
        auth.identity = auth.name
        auth.save(update_fields=['identity'])


class Migration(migrations.Migration):

    dependencies = [
        ('ui_automation', '0027_uiauthstate_auto_login'),
    ]

    operations = [
        migrations.AddField(
            model_name='uiauthstate',
            name='identity',
            field=models.CharField(blank=True, db_index=True, default='', max_length=128, verbose_name='逻辑标识'),
        ),
        migrations.RunPython(backfill_identity, migrations.RunPython.noop),
    ]
