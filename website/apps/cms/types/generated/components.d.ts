import type { Schema, Struct } from '@strapi/strapi';

export interface SharedFeature extends Struct.ComponentSchema {
  collectionName: 'components_shared_features';
  info: {
    displayName: 'Feature';
    icon: 'bulletList';
  };
  attributes: {
    bodyHtml: Schema.Attribute.Text;
    title: Schema.Attribute.String & Schema.Attribute.Required;
  };
}

export interface SharedStatusItem extends Struct.ComponentSchema {
  collectionName: 'components_shared_status_items';
  info: {
    displayName: 'Status item';
    icon: 'bulletList';
  };
  attributes: {
    label: Schema.Attribute.String & Schema.Attribute.Required;
    state: Schema.Attribute.Enumeration<['works', 'active', 'out']> &
      Schema.Attribute.Required &
      Schema.Attribute.DefaultTo<'works'>;
  };
}

declare module '@strapi/strapi' {
  export module Public {
    export interface ComponentSchemas {
      'shared.feature': SharedFeature;
      'shared.status-item': SharedStatusItem;
    }
  }
}
