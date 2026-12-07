# -*- coding: utf-8 -*-
{
    'name': 'Auto Client RUC & DNI Consulta Perú',
    'version': '1.0.0',
    'category': 'Localization / Peru',
    'summary': 'Consulta automática de RUC y DNI desde consultaperuapi.com para contactos en Odoo',
    'author': 'Custom Addon',
    'depends': [
        'base',
        'base_setup',
        'contacts',
        'l10n_latam_base',
    ],
    'data': [
        'views/res_config_settings_views.xml',
        'views/res_partner_views.xml',
    ],
    'installable': True,
    'application': False,
    'auto_install': False,
    'license': 'LGPL-3',
}
